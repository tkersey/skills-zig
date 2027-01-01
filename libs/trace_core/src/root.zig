const std = @import("std");
const BatchStart = @import("antigravity_tools.zig").BatchStart;
const jsonl_stream = @import("jsonl_core");
pub const SessionInput = @import("session_input.zig").SessionInput;
pub const antigravity_discovery = @import("antigravity_discovery.zig");
pub const antigravity_parser = @import("antigravity_parser.zig");
pub const claude_parser = @import("claude_parser.zig");
pub const fast_json = @import("fast_json.zig");
pub const iso_time = @import("iso_time.zig");
pub const git_repo = @import("git_repo.zig");
pub const sqlite_readonly = @import("sqlite_readonly.zig");
const usage_counters = @import("claude_usage.zig");
const stringField = claude_parser.stringField;
const objectField = claude_parser.objectField;
const boolField = claude_parser.boolField;
const dupOpt = claude_parser.dupOpt;
const freeOpt = claude_parser.freeOpt;
const replaceOpt = claude_parser.replaceOpt;
const replaceNullable = claude_parser.replaceNullable;
const isPiSessionHeader = claude_parser.isPiHeader;

pub const TraceFormat = enum {
    new_044_plus,
    mid_payload_meta,
    old_2025_08_root_meta,
    pi_session_jsonl,
    claude_code_jsonl,
    antigravity_transcript_jsonl,
    unknown,
};

pub const TraceSource = enum { none, codex, pi, claude, antigravity };

pub const TurnStatus = enum {
    complete,
    aborted,
    ongoing,
    @"error",
};

pub const ToolKind = enum {
    exec_command,
    mcp_tool,
    patch_apply,
    web_search,
    image_generation,
    spawn_agent,
    wait_agent,
    close_agent,
    unknown,
};

pub const ToolLifecycleStatus = enum {
    declared,
    completed,
    failed,
    unresolved,
    inferred,
    duplicate_suppressed,
    unknown,
};

pub const FileOp = enum {
    read,
    edit,
    write,
    delete,

    pub fn asString(self: FileOp) []const u8 {
        return switch (self) {
            .read => "read",
            .edit => "edit",
            .write => "write",
            .delete => "delete",
        };
    }
};

pub const TraceParseOptions = struct {
    max_input_bytes: usize = 64 * 1024 * 1024 * 1024,
    ongoing_threshold_secs: i64 = 60,
    as_of_ns: ?i128 = null,
    include_raw: bool = false,
    implicit_raw: bool = false,
    include_occurrences: bool = true,
    include_occurrence_payloads: bool = true,
    include_token_events: bool = false,
    include_session_edges: bool = true,
    include_message_bodies: bool = true,
    /// Derived output parts are unnecessary for queries that only need wrapper
    /// fields or raw source events. Text normalization still occurs without them.
    include_tool_output_parts: bool = true,
    /// Omits Codex occurrences that cannot be messages, token events or retained tool lines.
    /// The remaining occurrences keep the ordinals and identities of a complete parse.
    sparse_occurrences: bool = false,
    /// Records whether any output part failed even when parts are not encoded.
    inspect_tool_output_failures: bool = false,
    /// Retain the stable top N tools ordered by turn_index descending. This
    /// matches the tool_lifecycle dataset's limit semantics without retaining
    /// large payloads for rows that cannot reach that result.
    max_tools: ?usize = null,
    codex_tool_prefix: ?usize = null,
    count_omitted_tools: bool = true,
    sidecar_dir: ?std.Io.Dir = null,
    discovery_prefix: bool = false,
    discovery_prefix_exhausted: bool = false,
    discovery_object_free_eof: bool = false,
    claude_discovery: ?*const claude_parser.Discovery = null,
    antigravity_discovery: ?*const antigravity_parser.Discovery = null,
    antigravity_summary_cache: ?*antigravity_discovery.SummaryDbCache = null,
    antigravity_ancestor_opened: ?*usize = null,
    antigravity_edge_repo_filter: ?[]const u8 = null,
    antigravity_edge_repo_matcher: ?*const git_repo.RepoMatcher = null,
    admission: ?*const Admission = null,

    fn prefixFull(self: *const TraceParseOptions, trace: *const CanonicalSessionTrace) bool {
        const limit = self.codex_tool_prefix orelse return false;
        return self.max_tools == null and trace.tools.items.len >= limit;
    }

    fn omitTool(
        self: *const TraceParseOptions,
        allocator: std.mem.Allocator,
        trace: *CanonicalSessionTrace,
        turn: usize,
        id: []const u8,
    ) !void {
        if (self.count_omitted_tools) try rememberOmittedTool(allocator, trace, turn, id);
    }
};

pub const Admission = struct {
    antigravity_ancestry: enum { corpus, discovered } = .corpus,
    required_id: ?union(enum) {
        antigravity: [36]u8,
        any_source: []u8,
    } = null,
    excluded_antigravity_id: ?[]u8 = null,
    excluded_path: ?[]u8 = null,
    excluded_real_path: ?[]u8 = null,
    paths: std.StringHashMapUnmanaged(void) = .empty,

    pub fn initAlloc(allocator: std.mem.Allocator, paths: []const []const u8) !Admission {
        var admission = Admission{};
        errdefer admission.deinit(allocator);
        const capacity = std.math.cast(u32, paths.len) orelse return error.OutOfMemory;
        try admission.paths.ensureTotalCapacity(allocator, capacity);
        for (paths) |path| {
            const key = try std.fs.path.resolveAlloc(allocator, &.{path});
            const entry = admission.paths.getOrPutAssumeCapacity(key);
            if (entry.found_existing) allocator.free(key);
        }
        return admission;
    }

    pub fn deinit(self: *Admission, allocator: std.mem.Allocator) void {
        if (self.required_id) |id| {
            if (id == .any_source) allocator.free(id.any_source);
        }
        if (self.excluded_antigravity_id) |id| allocator.free(id);
        if (self.excluded_path) |path| allocator.free(path);
        if (self.excluded_real_path) |path| allocator.free(path);
        var keys = self.paths.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.paths.deinit(allocator);
    }

    pub fn setCurrentExclusionAlloc(
        self: *Admission,
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        antigravity_id: ?[]const u8,
        excluded_path: ?[]const u8,
    ) !void {
        if (antigravity_id) |id| {
            if (id.len > 0) try replaceOpt(allocator, &self.excluded_antigravity_id, id);
        }
        if (excluded_path) |path| {
            if (path.len == 0) return;
            try replaceOpt(allocator, &self.excluded_path, path);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const base = if (std.fs.path.isAbsolute(path)) std.Io.Dir.cwd() else dir;
            const len = base.realPathFile(io, path, &buffer) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
            try replaceOpt(allocator, &self.excluded_real_path, buffer[0..len]);
        }
    }

    pub fn hasExclusion(self: *const Admission) bool {
        return self.excluded_antigravity_id != null or
            self.excluded_path != null or
            self.excluded_real_path != null;
    }

    pub fn excludesAntigravityId(self: *const Admission, id: []const u8) bool {
        const excluded = self.excluded_antigravity_id orelse return false;
        return std.mem.eql(u8, excluded, id);
    }

    pub fn excludesPath(
        self: *const Admission,
        io: std.Io,
        dir: std.Io.Dir,
        path: []const u8,
    ) !bool {
        if (self.excluded_path) |excluded| {
            if (std.mem.eql(u8, excluded, path)) return true;
        }
        const real = self.excluded_real_path orelse return false;
        if (std.mem.eql(u8, real, path)) return true;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = if (std.fs.path.isAbsolute(path)) std.Io.Dir.cwd() else dir;
        const len = base.realPathFile(io, path, &buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return false,
        };
        return std.mem.eql(u8, real, buffer[0..len]);
    }

    pub fn admits(self: *const Admission, path: []const u8) bool {
        var buffer: [2 * std.fs.max_path_bytes]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&buffer);
        const key = std.fs.path.resolveAlloc(scratch.allocator(), &.{path}) catch return false;
        return self.paths.contains(key);
    }
};

pub const StreamMetrics = struct {
    bytes_read: usize = 0,
    lines_seen: usize = 0,
    prefix_exhausted: bool = false,
};

pub const RawTraceEvent = struct {
    path: []u8,
    line_number: usize,
    entry_type: []u8,
    event_type: ?[]u8 = null,
    timestamp: ?[]u8 = null,
    payload_json: ?[]u8 = null,
    raw_json: ?[]u8 = null,
    format: TraceFormat,

    pub fn deinit(self: *RawTraceEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.entry_type);
        if (self.event_type) |v| allocator.free(v);
        if (self.timestamp) |v| allocator.free(v);
        if (self.payload_json) |v| allocator.free(v);
        if (self.raw_json) |v| allocator.free(v);
    }
};

pub const SessionRecord = struct {
    session_id: ?[]u8 = null,
    path: []u8,
    source_format: TraceFormat = .unknown,
    date_group: ?[]u8 = null,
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
    turn_count: i64 = 0,
    total_tokens: ?i64 = null,
    input_tokens: ?i64 = null,
    cached_input_tokens: ?i64 = null,
    output_tokens: ?i64 = null,
    reasoning_output_tokens: ?i64 = null,
    is_ongoing: bool = false,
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
    first_user_prompt: ?[]u8 = null,
    last_user_prompt: ?[]u8 = null,
    workspace_paths: std.ArrayList([]u8) = .empty,
    artifact_paths: std.ArrayList([]u8) = .empty,
    workspace_paths_json: ?[]u8 = null,
    artifact_paths_json: ?[]u8 = null,
    has_non_linear_branches: bool = false,

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !SessionRecord {
        return .{ .path = try allocator.dupe(u8, path) };
    }

    pub fn deinit(self: *SessionRecord, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.session_id);
        allocator.free(self.path);
        freeOpt(allocator, self.date_group);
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
        freeOpt(allocator, self.status_reason);
        freeOpt(allocator, self.root_session_id);
        freeOpt(allocator, self.parent_session_id);
        freeOpt(allocator, self.parent_relation);
        freeOpt(allocator, self.control_parent_session_id);
        freeOpt(allocator, self.forked_from_session_id);
        freeOpt(allocator, self.service_tier);
        freeOpt(allocator, self.first_user_prompt);
        freeOpt(allocator, self.last_user_prompt);
        for (self.workspace_paths.items) |p| allocator.free(p);
        self.workspace_paths.deinit(allocator);
        for (self.artifact_paths.items) |p| allocator.free(p);
        self.artifact_paths.deinit(allocator);
        freeOpt(allocator, self.workspace_paths_json);
        freeOpt(allocator, self.artifact_paths_json);
    }
};

pub const prompt_excerpt_bytes_max: u32 = 512;

pub fn recordPromptExcerpt(
    allocator: std.mem.Allocator,
    session: *SessionRecord,
    raw_text: []const u8,
) !void {
    const trimmed = std.mem.trim(u8, raw_text, " \t\r\n");
    if (trimmed.len == 0) return;
    const bounded = utf8PrefixBounded(trimmed, prompt_excerpt_bytes_max);
    if (bounded.len == 0) return;
    if (session.first_user_prompt == null) {
        session.first_user_prompt = try allocator.dupe(u8, bounded);
    }
    try replaceOpt(allocator, &session.last_user_prompt, bounded);
}

const codex_injected_user_prefixes = [_][]const u8{
    "# AGENTS.md instructions for ",
    "<environment_context>",
    "<skill>",
    "<user_instructions>",
    "<INSTRUCTIONS>",
    "<permissions instructions>",
    "<subagent_notification>",
    "<turn_aborted>",
    "<collaboration_mode>",
};

fn isBlankText(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

fn hasCodexImages(payload: std.json.ObjectMap) bool {
    for ([_][]const u8{ "images", "local_images" }) |field| {
        const images = valueArray(payload.get(field) orelse continue) orelse continue;
        if (images.items.len > 0) return true;
    }
    return false;
}

fn codexUserEventText(payload: std.json.ObjectMap) ?[]const u8 {
    const text = stringField(payload, "message") orelse stringField(payload, "text") orelse "";
    if (isCodexInjectedUserText(text)) return null;
    if (!isBlankText(text)) return text;
    return if (hasCodexImages(payload)) "" else null;
}

fn isCodexInjectedUserText(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    for (codex_injected_user_prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    return false;
}

fn recordCodexUserMessage(
    allocator: std.mem.Allocator,
    session: *SessionRecord,
    obj: std.json.ObjectMap,
) !bool {
    const text = try messageTextAlloc(allocator, obj);
    defer allocator.free(text);
    if (isCodexInjectedUserText(text)) return false;
    try recordPromptExcerpt(allocator, session, text);
    return true;
}

pub fn utf8PrefixBounded(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xc0) == 0x80) : (end -= 1) {}
    return text[0..end];
}

test "prompt excerpts keep 511 and 512 ASCII bytes and cut 513 bytes to the limit" {
    const allocator = std.testing.allocator;
    const limit: usize = prompt_excerpt_bytes_max;
    const text: [limit + 1]u8 = @splat('p');
    for ([_]usize{ limit - 1, limit, limit + 1 }) |size| {
        var session = try SessionRecord.init(allocator, "prompt.jsonl");
        defer session.deinit(allocator);
        try recordPromptExcerpt(allocator, &session, text[0..size]);
        const kept = text[0..@min(size, limit)];
        try std.testing.expectEqualStrings(kept, session.first_user_prompt.?);
        try std.testing.expectEqualStrings(kept, session.last_user_prompt.?);
        try std.testing.expectEqualStrings(kept, utf8PrefixBounded(text[0..size], limit));
    }
}

test "prompt excerpts cut a multibyte sequence straddling byte 512 at its lead byte" {
    const allocator = std.testing.allocator;
    const limit: usize = prompt_excerpt_bytes_max;
    for ([_][]const u8{ "\u{e9}", "\u{20ac}", "\u{1f600}" }) |sequence| {
        for (0..sequence.len + 1) |before| {
            var text: [limit + 8]u8 = @splat('p');
            const start = limit - before;
            @memcpy(text[start..][0..sequence.len], sequence);
            const straddles = before != 0 and before != sequence.len;
            const kept = text[0..if (straddles) start else limit];
            var session = try SessionRecord.init(allocator, "prompt.jsonl");
            defer session.deinit(allocator);
            try recordPromptExcerpt(allocator, &session, &text);
            try std.testing.expect(std.unicode.utf8ValidateSlice(session.last_user_prompt.?));
            try std.testing.expectEqualStrings(kept, session.first_user_prompt.?);
            try std.testing.expectEqualStrings(kept, session.last_user_prompt.?);
            try std.testing.expectEqualStrings(kept, utf8PrefixBounded(&text, limit));
        }
    }
}

pub fn appendUniquePath(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]u8),
    path: []const u8,
) !void {
    if (path.len == 0) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, path)) return;
    }
    const copy = try allocator.dupe(u8, path);
    errdefer allocator.free(copy);
    try list.append(allocator, copy);
}

pub const TurnRecord = struct {
    session_id: ?[]u8 = null,
    path: []u8,
    turn_id: []u8,
    turn_index: i64,
    started_at: ?[]u8 = null,
    completed_at: ?[]u8 = null,
    duration_ms: ?i64 = null,
    status: TurnStatus = .ongoing,
    status_reason: ?[]u8 = null,
    user_message: ?[]u8 = null,
    user_preview: ?[]u8 = null,
    final_answer: ?[]u8 = null,
    final_answer_line: ?usize = null,
    assistant_preview: ?[]u8 = null,
    model: ?[]u8 = null,
    cwd: ?[]u8 = null,
    reasoning_effort: ?[]u8 = null,
    input_tokens: ?i64 = null,
    cached_input_tokens: ?i64 = null,
    output_tokens: ?i64 = null,
    reasoning_output_tokens: ?i64 = null,
    total_tokens: ?i64 = null,
    tool_count: i64 = 0,
    has_compaction: bool = false,
    thread_name: ?[]u8 = null,
    @"error": ?[]u8 = null,
    aborted_reason: ?[]u8 = null,
    spawned_worker_count: i64 = 0,
    origin: ?[]u8 = null,
    is_active_branch: ?bool = true,
    session_metadata_borrowed: bool = false,

    pub fn deinit(self: *TurnRecord, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.session_id);
        allocator.free(self.path);
        allocator.free(self.turn_id);
        freeOpt(allocator, self.started_at);
        freeOpt(allocator, self.completed_at);
        freeOpt(allocator, self.status_reason);
        freeOpt(allocator, self.user_message);
        freeOpt(allocator, self.user_preview);
        freeOpt(allocator, self.final_answer);
        freeOpt(allocator, self.assistant_preview);
        freeOpt(allocator, self.model);
        if (!self.session_metadata_borrowed) {
            freeOpt(allocator, self.cwd);
            freeOpt(allocator, self.thread_name);
        }
        freeOpt(allocator, self.reasoning_effort);
        freeOpt(allocator, self.@"error");
        freeOpt(allocator, self.aborted_reason);
        freeOpt(allocator, self.origin);
    }
};

pub const ToolLifecycleRecord = struct {
    session_id: ?[]u8 = null,
    path: []u8,
    turn_id: ?[]u8 = null,
    turn_index: ?i64 = null,
    started_at: ?[]u8 = null,
    completed_at: ?[]u8 = null,
    call_id: ?[]u8 = null,
    kind: ToolKind = .unknown,
    tool_name: ?[]u8 = null,
    namespace: ?[]u8 = null,
    arguments_json: ?[]u8 = null,
    input_text: ?[]u8 = null,
    output_text: ?[]u8 = null,
    output_parts_json: ?[]u8 = null,
    // Serialized parts are appended in source order and joined once at EOF.
    // They retain yielded output even when a later result completes the call.
    output_parts: std.ArrayList([]u8) = .empty,
    command_text: ?[]u8 = null,
    cwd: ?[]u8 = null,
    exit_code: ?i64 = null,
    duration_ms: ?i64 = null,
    mcp_server: ?[]u8 = null,
    mcp_tool: ?[]u8 = null,
    patch_success: ?bool = null,
    patch_changes_json: ?[]u8 = null,
    touched_paths: std.ArrayList([]u8) = .empty,
    touched_paths_json: ?[]u8 = null,
    file_op: ?FileOp = null,
    web_query: ?[]u8 = null,
    web_url: ?[]u8 = null,
    image_prompt: ?[]u8 = null,
    lifecycle_status: ToolLifecycleStatus = .unknown,
    declared_line: ?i64 = null,
    finalized_line: ?i64 = null,
    batch_start: ?*BatchStart = null,
    cwd_borrowed: bool = false,
    failed_part_seen: bool = false,

    pub fn hasFailedOutputPart(self: *const ToolLifecycleRecord) bool {
        return self.patch_success == false or self.failed_part_seen;
    }

    pub fn deinit(self: *ToolLifecycleRecord, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.session_id);
        allocator.free(self.path);
        freeOpt(allocator, self.turn_id);
        BatchStart.releaseText(self.batch_start, allocator, self.started_at);
        freeOpt(allocator, self.completed_at);
        freeOpt(allocator, self.call_id);
        freeOpt(allocator, self.tool_name);
        freeOpt(allocator, self.namespace);
        freeOpt(allocator, self.arguments_json);
        freeOpt(allocator, self.input_text);
        freeOpt(allocator, self.output_text);
        freeOpt(allocator, self.output_parts_json);
        for (self.output_parts.items) |part| allocator.free(part);
        self.output_parts.deinit(allocator);
        freeOpt(allocator, self.command_text);
        if (!self.cwd_borrowed) freeOpt(allocator, self.cwd);
        freeOpt(allocator, self.mcp_server);
        freeOpt(allocator, self.mcp_tool);
        freeOpt(allocator, self.patch_changes_json);
        for (self.touched_paths.items) |p| allocator.free(p);
        self.touched_paths.deinit(allocator);
        freeOpt(allocator, self.touched_paths_json);
        freeOpt(allocator, self.web_query);
        freeOpt(allocator, self.web_url);
        freeOpt(allocator, self.image_prompt);
    }
};

pub const SessionGraphNode = struct {
    session_id: ?[]u8 = null,
    path: []u8,
    thread_name: ?[]u8 = null,
    cwd: ?[]u8 = null,
    model: ?[]u8 = null,
    status: ?[]u8 = null,
    is_external_worker: bool = false,
    is_inline_worker: bool = false,
};

pub const SessionGraphEdge = struct {
    parent_session_id: ?[]u8 = null,
    worker_session_id: ?[]u8 = null,
    parent_path: ?[]u8 = null,
    worker_path: ?[]u8 = null,
    call_id: ?[]u8 = null,
    agent_nickname: ?[]u8 = null,
    agent_role: ?[]u8 = null,
    model: ?[]u8 = null,
    reasoning_effort: ?[]u8 = null,
    spawned_at: ?[]u8 = null,
    prompt_preview: ?[]u8 = null,
    worker_status: ?[]u8 = null,
    agent_path: ?[]u8 = null,
    batch_start: ?*BatchStart = null,
    nickname_borrowed: bool = false,
    role_borrowed: bool = false,
    status_borrowed: bool = false,

    pub fn deinit(self: *SessionGraphEdge, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.parent_session_id);
        freeOpt(allocator, self.worker_session_id);
        freeOpt(allocator, self.parent_path);
        freeOpt(allocator, self.worker_path);
        freeOpt(allocator, self.call_id);
        if (!self.nickname_borrowed) freeOpt(allocator, self.agent_nickname);
        if (!self.role_borrowed) freeOpt(allocator, self.agent_role);
        freeOpt(allocator, self.model);
        freeOpt(allocator, self.reasoning_effort);
        BatchStart.releaseText(self.batch_start, allocator, self.spawned_at);
        freeOpt(allocator, self.prompt_preview);
        if (!self.status_borrowed) freeOpt(allocator, self.worker_status);
        freeOpt(allocator, self.agent_path);
    }
};

pub const TraceOccurrence = struct {
    source_event_id: [71]u8,
    line_number: usize,
    ordinal: usize,
    turn_index: ?i64 = null,
    entry_type: []u8,
    event_type: ?[]u8 = null,
    role: ?[]u8 = null,
    timestamp: ?[]u8 = null,
    payload_json: ?[]u8 = null,
    raw_json: ?[]u8 = null,
    text: ?[]u8 = null,
    message_visible: bool = true,
    private: bool = false,
    format: TraceFormat = .unknown,
    message_id: ?[]u8 = null,
    native_id: ?[]u8 = null,
    native_parent_id: ?[]u8 = null,

    pub fn init(
        allocator: std.mem.Allocator,
        path: []const u8,
        line_number: usize,
        ordinal: usize,
        turn_index: ?i64,
        entry_type: []const u8,
        event_type: ?[]const u8,
        role: ?[]const u8,
        text: ?[]const u8,
        private: bool,
    ) !TraceOccurrence {
        var occurrence = TraceOccurrence{
            .source_event_id = computeSourceEventId(path, line_number, ordinal),
            .line_number = line_number,
            .ordinal = ordinal,
            .turn_index = turn_index,
            .entry_type = try allocator.dupe(u8, entry_type),
            .private = private,
        };
        errdefer occurrence.deinit(allocator);
        occurrence.event_type = try dupOpt(allocator, event_type);
        occurrence.role = try dupOpt(allocator, role);
        occurrence.text = try dupOpt(allocator, text);
        return occurrence;
    }

    pub fn deinit(self: *TraceOccurrence, allocator: std.mem.Allocator) void {
        allocator.free(self.entry_type);
        freeOpt(allocator, self.event_type);
        freeOpt(allocator, self.role);
        freeOpt(allocator, self.timestamp);
        freeOpt(allocator, self.payload_json);
        freeOpt(allocator, self.raw_json);
        freeOpt(allocator, self.text);
        freeOpt(allocator, self.message_id);
        freeOpt(allocator, self.native_id);
        freeOpt(allocator, self.native_parent_id);
    }

    pub fn sourceEventId(self: *const TraceOccurrence) []const u8 {
        return &self.source_event_id;
    }
};

pub const TokenEventRecord = struct {
    occurrence_index: usize,
    persisted_ordinal: ?u64 = null,
    turn_index: ?i64,
    input_tokens: ?i64 = null,
    cached_input_tokens: ?i64 = null,
    output_tokens: ?i64 = null,
    reasoning_output_tokens: ?i64 = null,
    total_tokens: ?i64 = null,
    total_input_tokens: ?i64 = null,
    total_cached_input_tokens: ?i64 = null,
    total_output_tokens: ?i64 = null,
    total_reasoning_output_tokens: ?i64 = null,
    total_total_tokens: ?i64 = null,
    last_input_tokens: ?i64 = null,
    last_cached_input_tokens: ?i64 = null,
    last_output_tokens: ?i64 = null,
    last_reasoning_output_tokens: ?i64 = null,
    last_total_tokens: ?i64 = null,
    has_total_usage: bool = false,
    has_last_usage: bool = false,
    usage_model: ?[]const u8 = null,
    request_key: ?[]u8 = null,
    request_record: ?[]const u8 = null,
    usage_finality: ?[]const u8 = null,
    quantity_state: ?[]const u8 = null,
    cache_creation_input_tokens: ?i64 = null,
    model: ?[]u8 = null,
    model_borrowed: bool = false,
    service_tier: ?[]u8 = null,

    pub fn deinit(self: *TokenEventRecord, allocator: std.mem.Allocator) void {
        if (!self.model_borrowed) freeOpt(allocator, self.model);
        freeOpt(allocator, self.service_tier);
        freeOpt(allocator, self.request_key);
    }
};

pub const MessageTextPart = struct {
    text: []u8,

    pub fn deinit(self: *MessageTextPart, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

pub fn messageTextPartsFromPayloadAlloc(
    allocator: std.mem.Allocator,
    payload_json: []const u8,
) ![]MessageTextPart {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload_json, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    });
    defer parsed.deinit();
    const payload = switch (parsed.value) {
        .object => |map| map,
        else => return error.InvalidMessagePayload,
    };
    // Pi keeps the persisted entry envelope as its occurrence payload so that
    // entry IDs and parent IDs remain available to exact source consumers.
    if (std.mem.eql(u8, stringField(payload, "type") orelse "", "message")) {
        if (objectField(payload, "message")) |message| {
            return messageTextPartsAlloc(allocator, message);
        }
    }
    return messageTextPartsAlloc(allocator, payload);
}

pub fn freeMessageTextParts(allocator: std.mem.Allocator, parts: []MessageTextPart) void {
    for (parts) |*part| part.deinit(allocator);
    allocator.free(parts);
}

pub const CanonicalSessionTrace = struct {
    session: SessionRecord,
    turns: std.ArrayList(TurnRecord) = .empty,
    tools: std.ArrayList(ToolLifecycleRecord) = .empty,
    omitted_tool_call_ids: std.StringHashMapUnmanaged(void) = .empty,
    graph_edges: std.ArrayList(SessionGraphEdge) = .empty,
    occurrences: std.ArrayList(TraceOccurrence) = .empty,
    occurrences_omitted: usize = 0,
    token_events: std.ArrayList(TokenEventRecord) = .empty,
    warnings: std.ArrayList([]u8) = .empty,
    source: TraceSource = .none,
    source_unparsed: bool = false,
    parsed_file_stat: ?std.Io.File.Stat = null,
    claude_limitations: claude_parser.Limitations = .{},
    claude_discovery: ?claude_parser.Discovery = null,
    claude_discovery_bytes: usize = 0,
    /// The parent transcript whose admission this Claude worker's lineage rests on.
    claude_admitted_parent: ?[]u8 = null,
    antigravity_limitations: antigravity_parser.Limitations = .{},
    antigravity_discovery: ?antigravity_parser.Discovery = null,
    antigravity_discovery_bytes: usize = 0,

    pub fn matchesSessionId(
        self: *const CanonicalSessionTrace,
        wanted: []const u8,
        antigravity_only: bool,
    ) bool {
        if (antigravity_only and self.source != .antigravity) return false;
        if (self.source == .antigravity and self.source_unparsed) return false;
        return std.mem.eql(u8, self.session.session_id orelse return false, wanted);
    }

    fn verifyAdmission(self: *const CanonicalSessionTrace, admission: ?*const Admission) !void {
        const required = (admission orelse return).required_id orelse return;
        const matched = switch (required) {
            .antigravity => |*id| self.matchesSessionId(id, true),
            .any_source => |id| self.matchesSessionId(id, false),
        };
        if (!matched) return error.SessionNotFound;
    }

    pub fn deinit(self: *CanonicalSessionTrace, allocator: std.mem.Allocator) void {
        self.releaseRecords(allocator);
        self.session.deinit(allocator);
        for (self.warnings.items) |warning| allocator.free(warning);
        self.warnings.deinit(allocator);
        if (self.claude_discovery) |*discovery| discovery.deinit(allocator);
        if (self.claude_admitted_parent) |path| allocator.free(path);
        if (self.antigravity_discovery) |*discovery| discovery.deinit(allocator);
    }

    fn releaseOmittedTools(self: *CanonicalSessionTrace, allocator: std.mem.Allocator) void {
        var ids = self.omitted_tool_call_ids.keyIterator();
        while (ids.next()) |id| allocator.free(id.*);
        self.omitted_tool_call_ids.clearAndFree(allocator);
    }

    /// Frees the rows of every relation but the session, keeping what describes the transcript.
    pub fn releaseRecords(self: *CanonicalSessionTrace, allocator: std.mem.Allocator) void {
        self.releaseOmittedTools(allocator);
        inline for (.{ "turns", "tools", "graph_edges", "occurrences", "token_events" }) |name| {
            const records = &@field(self, name);
            for (records.items) |*record| record.deinit(allocator);
            records.clearAndFree(allocator);
        }
    }
};

pub fn parseRawTraceEvent(
    allocator: std.mem.Allocator,
    path: []const u8,
    line_number: usize,
    line: []const u8,
) !?RawTraceEvent {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
    defer parsed.deinit();
    const root = valueObject(parsed.value) orelse return null;
    if (stringField(root, "record_type")) |record_type| {
        if (std.mem.eql(u8, record_type, "state")) return null;
    }
    const classification = classifyRawEvent(root);
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    var event = RawTraceEvent{
        .path = owned_path,
        .line_number = line_number,
        .entry_type = try allocator.dupe(u8, classification.entry_type),
        .format = classification.format,
    };
    // The separate path cleanup remains armed until the event is returned.
    errdefer {
        allocator.free(event.entry_type);
        freeOpt(allocator, event.event_type);
        freeOpt(allocator, event.timestamp);
        freeOpt(allocator, event.payload_json);
        freeOpt(allocator, event.raw_json);
    }
    event.event_type = try dupOpt(allocator, classification.event_type);
    event.timestamp = try dupOpt(
        allocator,
        if (classification.format == .antigravity_transcript_jsonl)
            stringField(root, "created_at")
        else
            bestTimestamp(root),
    );
    if (classification.format == .antigravity_transcript_jsonl) {
        event.payload_json = try antigravity_parser.rawPayloadJsonAlloc(allocator, root, trimmed);
    } else if (classification.format == .pi_session_jsonl) {
        event.payload_json = try piPayloadJsonAlloc(allocator, root);
    } else if (root.get("payload")) |payload| {
        event.payload_json = try stringifyJsonValue(allocator, payload);
    }
    event.raw_json = try allocator.dupe(u8, trimmed);
    return event;
}

const RawEventClassification = struct {
    entry_type: []const u8,
    event_type: ?[]const u8,
    format: TraceFormat,
};

fn classifyRawEvent(root: std.json.ObjectMap) RawEventClassification {
    if (antigravity_parser.isAntigravitySignature(root)) {
        return .{
            .entry_type = stringField(root, "type").?,
            .event_type = stringField(root, "source"),
            .format = .antigravity_transcript_jsonl,
        };
    }
    if (isPiStandaloneEntry(root)) {
        const message = objectField(root, "message");
        return .{
            .entry_type = stringField(root, "type").?,
            .event_type = if (message) |value| stringField(value, "role") else null,
            .format = .pi_session_jsonl,
        };
    }
    var entry_type: []const u8 = "unknown";
    var event_type: ?[]const u8 = null;
    var format: TraceFormat = .unknown;

    if (stringField(root, "type")) |root_type| {
        entry_type = root_type;
        format = .new_044_plus;
        if (std.mem.eql(u8, root_type, "event_msg")) {
            if (objectField(root, "payload")) |payload| event_type = stringField(payload, "type");
        } else if (std.mem.eql(u8, root_type, "response_item")) {
            if (objectField(root, "payload")) |payload| event_type = stringField(payload, "type");
        }
    } else if (root.get("payload") != null) {
        entry_type = "payload";
        format = .mid_payload_meta;
        if (objectField(root, "payload")) |payload| event_type = stringField(payload, "type");
    } else {
        format = .old_2025_08_root_meta;
        if (root.get("id") != null and root.get("timestamp") != null) {
            entry_type = "session_meta";
        } else if (root.get("call_id") != null and
            root.get("arguments") != null and root.get("name") != null)
        {
            entry_type = "function_call";
            event_type = "function_call";
        } else if (root.get("call_id") != null and root.get("output") != null) {
            entry_type = "function_call_output";
            event_type = "function_call_output";
        } else if (root.get("role") != null and root.get("content") != null) {
            entry_type = "message";
            event_type = stringField(root, "role");
        } else if (root.get("encrypted_content") != null) {
            entry_type = "reasoning";
            event_type = "reasoning";
        } else {
            format = .unknown;
        }
    }

    return .{ .entry_type = entry_type, .event_type = event_type, .format = format };
}

pub fn parseSessionTrace(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: TraceParseOptions,
) !CanonicalSessionTrace {
    var sidecar_options = options;
    if (sidecar_options.sidecar_dir == null) sidecar_options.sidecar_dir = dir;
    const file = try antigravity_discovery.openTranscriptFile(io, dir, path);
    defer file.close(io);

    const stat = try file.stat(io);
    var reader = file.reader(io, &.{});
    var trace = parseSessionSource(
        io,
        allocator,
        path,
        &reader.interface,
        stat.mtime.nanoseconds,
        sidecar_options,
        false,
    ) catch |err| return SessionInput.preserveCancel(&reader, err);
    trace.parsed_file_stat = stat;
    return trace;
}

/// Parses the caller-owned immutable session bytes. The path selects compression
/// and provenance; it is never reopened. `source_mtime_ns` is observed by the caller
/// from the same held source file and is used only for ongoing-turn status.
pub fn parseSessionTraceBytes(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    content: []const u8,
    source_mtime_ns: i128,
    options: TraceParseOptions,
) !CanonicalSessionTrace {
    var reader = std.Io.Reader.fixed(content);
    return parseSessionSource(io, allocator, path, &reader, source_mtime_ns, options, false);
}

fn parseSessionSource(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    raw_reader: *std.Io.Reader,
    source_mtime_ns: i128,
    options: TraceParseOptions,
    comptime summary: bool,
) !CanonicalSessionTrace {
    const Ignore = struct {
        fn visit(_: void, _: []const u8, _: usize) !void {}
    };
    var input = try SessionInput.init(allocator, path, raw_reader, options.max_input_bytes);
    defer input.deinit(allocator);
    var bounded = input.reader().limited(.limited(options.max_input_bytes +| 1), &.{});
    var metrics = StreamMetrics{};
    const parse = if (summary)
        parseSessionSummaryTraceReaderWithVisitorMetrics
    else
        parseSessionTraceReaderWithVisitorMetrics;
    var result = parse(
        io,
        allocator,
        path,
        &bounded.interface,
        source_mtime_ns,
        options,
        {},
        Ignore.visit,
        &metrics,
    ) catch |err| return input.sourceError(err);
    errdefer result.deinit(allocator);
    const total_bytes = metrics.bytes_read +| result.antigravity_discovery_bytes;
    if (total_bytes > options.max_input_bytes) return error.SessionInputByteBoundExceeded;
    return result;
}

test "compressed file entry points preserve decoded evidence and input bounds" {
    const source = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"compressed\"}}\n";
    const block: u24 = source.len * 8 + 1;
    const frame = "\x28\xb5\x2f\xfd" ++ [_]u8{ 0x20, source.len } ++
        [_]u8{ @truncate(block), @truncate(block >> 8), @truncate(block >> 16) } ++ source;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "session.jsonl.zst", .data = frame });
    inline for (.{ parseSessionTrace, parseSessionSummaryTrace }) |parse| {
        var trace = try parse(
            std.testing.io,
            tmp.dir,
            std.testing.allocator,
            "session.jsonl.zst",
            .{ .max_input_bytes = source.len },
        );
        defer trace.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("compressed", trace.session.session_id.?);
        try std.testing.expectEqual(@as(usize, 0), trace.warnings.items.len);
        try std.testing.expectError(error.SessionInputByteBoundExceeded, parse(
            std.testing.io,
            tmp.dir,
            std.testing.allocator,
            "session.jsonl.zst",
            .{ .max_input_bytes = source.len - 1 },
        ));
    }
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "session.jsonl.zst",
        frame,
        0,
        .{},
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("compressed", trace.session.session_id.?);
}

test "Claude transcripts are admitted and contradicting signatures still fail" {
    const claude = "{\"type\":\"file-history-snapshot\"}\n" ++
        "{\"type\":\"user\",\"sessionId\":\"claude\",\"uuid\":\"message-1\"," ++
        "\"message\":{\"role\":\"user\",\"content\":\"hello\"}}\n";
    const late_claude = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"codex\"}}\n" ++
        "{\"type\":\"user\",\"sessionId\":\"claude\",\"uuid\":\"message-1\"}\n";
    const late_codex = "{\"type\":\"user\",\"sessionId\":\"claude\",\"uuid\":\"message-1\"}\n" ++
        "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n";
    inline for (.{ parseSessionTraceReader, parseSessionSummaryTraceReader }) |parse| {
        var reader: std.Io.Reader = .fixed(claude);
        var trace = try parse(
            std.testing.io,
            std.testing.allocator,
            "claude.jsonl",
            &reader,
            0,
            .{},
        );
        defer trace.deinit(std.testing.allocator);
        try std.testing.expectEqual(TraceSource.claude, trace.source);
        try std.testing.expectEqualStrings("claude", trace.session.session_id.?);
        for ([_][]const u8{ late_claude, late_codex }) |source| {
            var mixed: std.Io.Reader = .fixed(source);
            try std.testing.expectError(error.UnsupportedSessionFormat, parse(
                std.testing.io,
                std.testing.allocator,
                "mixed.jsonl",
                &mixed,
                0,
                .{},
            ));
        }
    }
}

pub fn parseSessionTraceReader(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: *std.Io.Reader,
    source_mtime_ns: i128,
    options: TraceParseOptions,
) !CanonicalSessionTrace {
    const Ignore = struct {
        fn visit(_: void, _: []const u8, _: usize) !void {}
    };
    return parseSessionTraceReaderWithVisitor(
        io,
        allocator,
        path,
        reader,
        source_mtime_ns,
        options,
        {},
        Ignore.visit,
    );
}

pub fn parseSessionTraceReaderWithVisitor(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: *std.Io.Reader,
    source_mtime_ns: i128,
    options: TraceParseOptions,
    context: anytype,
    comptime visit: anytype,
) !CanonicalSessionTrace {
    var metrics = StreamMetrics{};
    return parseSessionTraceReaderWithVisitorMetrics(
        io,
        allocator,
        path,
        reader,
        source_mtime_ns,
        options,
        context,
        visit,
        &metrics,
    );
}

const scratch_retention_limit = 1024 * 1024;
const MessageDigestMap = std.AutoHashMap([std.crypto.hash.sha2.Sha256.digest_length]u8, u8);

/// Parsed strings borrow the current line or this arena only until reset.
/// Every retained trace field is separately owned by the result allocator.
const ParseScratch = struct {
    arena: std.heap.ArenaAllocator,

    fn init(allocator: std.mem.Allocator) ParseScratch {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    fn deinit(self: *ParseScratch) void {
        self.arena.deinit();
    }

    fn reset(self: *ParseScratch) void {
        // Reset retains at most one used and one free node; include both headers.
        const node_bytes = @sizeOf(@TypeOf(self.arena.state.used_list.?.*));
        const payload_limit = scratch_retention_limit - 2 * node_bytes;
        if (!self.arena.reset(.{ .retain_with_limit = payload_limit })) {
            // Failed arena shrinking may retain the old oversized chunk.
            self.arena.deinit();
            self.arena.state = .init;
        }
        std.debug.assert(self.arena.queryCapacity() <= payload_limit);
    }

    fn parse(self: *ParseScratch, line: []const u8) !?std.json.ObjectMap {
        const value = try fast_json.parseValueLeaky(self.arena.allocator(), line);
        return valueObject(value);
    }
};

const ParsedRecord = struct {
    root: std.json.ObjectMap,
    root_type: ?[]const u8,
    payload: ?std.json.ObjectMap,
    timestamp: ?[]const u8,
    line_number: usize,
    line: []const u8,

    fn init(root: std.json.ObjectMap, number: usize, line: []const u8) ParsedRecord {
        return .{
            .root = root,
            .root_type = stringField(root, "type"),
            .payload = objectField(root, "payload"),
            .timestamp = bestTimestamp(root),
            .line_number = number,
            .line = line,
        };
    }

    fn isState(self: ParsedRecord) bool {
        return std.mem.eql(u8, stringField(self.root, "record_type") orelse "", "state");
    }

    fn ordinal(self: ParsedRecord) ?u64 {
        return ordinalField(self.root, "ordinal");
    }

    fn isInherited(self: ParsedRecord, session: SessionRecord) bool {
        const start = session.subagent_history_start_ordinal orelse return false;
        const position = self.ordinal() orelse return false;
        return position < start;
    }
};

fn appendMalformedWarning(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    line_number: usize,
) !void {
    const warning = try allocator.print(
        "{s}:{d}: malformed JSONL skipped",
        .{ trace.session.path, line_number },
    );
    errdefer allocator.free(warning);
    try trace.warnings.append(allocator, warning);
}

pub const DiscoveryPrefix = struct {
    bytes: []u8,
    parse_len: usize,
    source: TraceSource = .none,
    prefix_exhausted: bool = false,
    object_free_eof: bool = false,

    pub fn deinit(self: *DiscoveryPrefix, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.* = undefined;
    }

    pub fn parsed(self: DiscoveryPrefix) []const u8 {
        return self.bytes[0..self.parse_len];
    }
};

pub fn readDiscoveryPrefixAlloc(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    max_line_bytes: usize,
) !DiscoveryPrefix {
    return readPrefix(allocator, reader, max_line_bytes, false);
}

pub fn readSessionDiscoveryPrefixAlloc(
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: *std.Io.Reader,
    max_line_bytes: usize,
) !DiscoveryPrefix {
    const layout = antigravity_parser.PathIdentity.read(path);
    return readPrefix(allocator, reader, max_line_bytes, layout.canonical_layout);
}

fn readPrefix(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    max_line_bytes: usize,
    canonical: bool,
) !DiscoveryPrefix {
    var consumed: std.ArrayList(u8) = .empty;
    errdefer consumed.deinit(allocator);
    var collector = ConsumedBytes{ .allocator = allocator, .bytes = &consumed };
    var lines = try jsonl_stream.Stream.init(allocator, reader, .{
        .max_line_bytes = max_line_bytes,
        .chunk_observer = collector.observer(),
    });
    defer lines.deinit();
    var scratch = ParseScratch.init(allocator);
    defer scratch.deinit();
    var prefix = DiscoveryPrefix{ .bytes = &.{}, .parse_len = 0 };
    var check_empty = canonical;
    while (check_empty or lines.line_number <= claude_parser.prefix_lines_max) {
        if (lines.line_number > 0) {
            const cap = if (check_empty) max_line_bytes else claude_parser.prefix_bytes_max;
            const budget = cap -| lines.line_start_offset;
            lines.max_line_bytes = @max(@min(max_line_bytes, budget), 1);
        }
        const next = lines.next() catch |err| switch (err) {
            error.LineTooLong => if (lines.line_number == 0 or check_empty) return err else {
                prefix.prefix_exhausted = true;
                break;
            },
            else => return err,
        };
        const record = next orelse {
            prefix.object_free_eof = check_empty;
            break;
        };
        if (check_empty and record.end_offset > max_line_bytes) return error.LineTooLong;
        if (claude_parser.withinPrefix(record.number, record.end_offset +| 1)) {
            prefix.parse_len = lines.line_start_offset;
        } else {
            prefix.prefix_exhausted = true;
            if (!check_empty) break;
        }
        const line = std.mem.trim(u8, record.bytes, " \t\r\n");
        if (line.len == 0 or line[0] != '{') continue;
        defer scratch.reset();
        const root = (scratch.parse(line) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        }) orelse continue;
        if (prefix.prefix_exhausted) break;
        check_empty = false;
        if (prefix.source == .none) {
            prefix.source = signatureSource(claude_parser.signature(root, record.number));
        }
        if (prefix.source == .none) continue;
        if (prefix.source != .claude or claude_parser.isPrefixSeed(root)) break;
    }
    prefix.bytes = try consumed.toOwnedSlice(allocator);
    return prefix;
}

fn signatureSource(signature: claude_parser.Signature) TraceSource {
    return switch (signature) {
        .neutral => .none,
        .codex => .codex,
        .pi => .pi,
        .claude => .claude,
        .antigravity => .antigravity,
    };
}

const ConsumedBytes = struct {
    allocator: std.mem.Allocator,
    bytes: *std.ArrayList(u8),

    fn observer(self: *ConsumedBytes) jsonl_stream.ChunkObserver {
        return .{ .context = self, .observeFn = observe };
    }

    fn observe(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *ConsumedBytes = @ptrCast(@alignCast(context));
        try self.bytes.appendSlice(self.allocator, bytes);
    }
};

pub fn parseSessionTraceReaderWithVisitorMetrics(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: *std.Io.Reader,
    source_mtime_ns: i128,
    options: TraceParseOptions,
    context: anytype,
    comptime visit: anytype,
    metrics: *StreamMetrics,
) !CanonicalSessionTrace {
    var trace = CanonicalSessionTrace{ .session = try SessionRecord.init(allocator, path) };
    errdefer trace.deinit(allocator);
    trace.session.date_group = try deriveDateGroup(allocator, path);
    var parser = TraceParser{
        .allocator = allocator,
        .trace = &trace,
        .options = options,
        .seen_messages = MessageDigestMap.init(allocator),
        .tool_lookup = .{ .enabled = options.max_tools == null },
    };
    defer parser.seen_messages.deinit();
    defer parser.turn_ids.deinit(allocator);
    defer parser.tool_lookup.deinit(allocator);
    var pi_parser = PiParser.init(allocator, &trace, options, false);
    defer pi_parser.deinit();
    var claude = claude_parser.ClaudeParser.init(io, allocator, &trace, options, false);
    defer claude.deinit();
    var antigravity = antigravity_parser.AntigravityParser.init(allocator, &trace, options, false);
    defer antigravity.deinit();
    trace.source = try parseSessionLines(
        allocator,
        &trace,
        reader,
        context,
        visit,
        metrics,
        &parser,
        &pi_parser,
        &claude,
        &antigravity,
        options,
    );
    switch (trace.source) {
        .pi => try pi_parser.finish(io, source_mtime_ns),
        .claude => try claude.finish(io, source_mtime_ns),
        .antigravity => try antigravity.finish(
            io,
            source_mtime_ns,
            metrics.bytes_read,
            metrics.prefix_exhausted,
        ),
        .codex, .none => {
            try suppressCoveredSnapshots(allocator, &trace.token_events);
            try finalizeTrace(io, allocator, &trace, source_mtime_ns, options);
        },
    }
    try finalizeCanonicalArrays(allocator, &trace);
    try trace.verifyAdmission(options.admission);
    return trace;
}

fn finalizeCanonicalArrays(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
) !void {
    trace.releaseOmittedTools(allocator);
    const cwd = trace.session.cwd orelse "";
    const workspaces: []const []const u8 = if (trace.session.workspace_paths.items.len > 0)
        trace.session.workspace_paths.items
    else if (cwd.len > 0) &.{cwd} else &.{};
    if (workspaces.len > 0) {
        const json = try serializeStringArrayAlloc(allocator, workspaces);
        errdefer allocator.free(json);
        freeOpt(allocator, trace.session.workspace_paths_json);
        trace.session.workspace_paths_json = json;
    }
    if (trace.session.artifact_paths.items.len > 0) {
        const json = try serializeStringArrayAlloc(allocator, trace.session.artifact_paths.items);
        errdefer allocator.free(json);
        freeOpt(allocator, trace.session.artifact_paths_json);
        trace.session.artifact_paths_json = json;
    }
    for (trace.tools.items) |*tool| {
        if (tool.touched_paths.items.len == 0) continue;
        const json = try serializeStringArrayAlloc(allocator, tool.touched_paths.items);
        errdefer allocator.free(json);
        freeOpt(allocator, tool.touched_paths_json);
        tool.touched_paths_json = json;
    }
}

pub fn serializeStringArrayAlloc(
    allocator: std.mem.Allocator,
    items: []const []const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, items, .{});
}

const PendingLine = struct {
    bytes: []u8,
    gap_after: bool = false,
    number: usize,
    end_offset: usize,
};

const SourceState = struct {
    decided: ?TraceSource = null,
    prefix_only: bool = false,
    incomplete: bool = false,
    pending: std.ArrayList(PendingLine) = .empty,
    saw_record: bool = false,
    saw_line: bool = false,
    codex_vote: bool = false,

    fn deinit(self: *SourceState, allocator: std.mem.Allocator) void {
        for (self.pending.items) |pending| allocator.free(pending.bytes);
        self.pending.deinit(allocator);
    }

    fn buffer(
        self: *SourceState,
        allocator: std.mem.Allocator,
        line: []const u8,
        number: usize,
        end_offset: usize,
    ) !void {
        const owned = try allocator.dupe(u8, line);
        errdefer allocator.free(owned);
        try self.pending.append(allocator, .{
            .bytes = owned,
            .number = number,
            .end_offset = end_offset,
        });
    }

    fn decide(self: *SourceState, line_signature: claude_parser.Signature) void {
        self.decided = if (line_signature == .neutral) .codex else signatureSource(line_signature);
    }

    fn admit(self: *SourceState, line_signature: claude_parser.Signature) !void {
        const decided = self.decided.?;
        const conflicting = switch (decided) {
            .codex => line_signature == .claude or line_signature == .pi or
                line_signature == .antigravity,
            .claude => line_signature == .codex or line_signature == .pi or
                line_signature == .antigravity,
            .pi => line_signature == .claude or line_signature == .codex or
                line_signature == .antigravity,
            .antigravity => line_signature == .claude or line_signature == .codex or
                line_signature == .pi,
            .none => unreachable,
        };
        if (conflicting) return error.UnsupportedSessionFormat;
        if (line_signature == .codex) self.codex_vote = true;
    }

    fn source(self: *const SourceState) !TraceSource {
        const decided = self.decided orelse return if (self.saw_line) .codex else .none;
        if (decided != .codex) return decided;
        if (self.codex_vote) return .codex;
        if (self.saw_record and !self.prefix_only) return error.UnclassifiedSessionFormat;
        return .none;
    }
};

const LineSinks = struct {
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    facts: *SessionFacts,
    pi_parser: *PiParser,
    claude: *claude_parser.ClaudeParser,
    antigravity: *antigravity_parser.AntigravityParser,

    fn apply(
        self: LineSinks,
        parser: anytype,
        source: TraceSource,
        root: std.json.ObjectMap,
        number: usize,
        end_offset: usize,
        line: []const u8,
    ) !void {
        switch (source) {
            .pi => try self.pi_parser.apply(ParsedRecord.init(root, number, line)),
            .claude => try self.claude.apply(root, number, end_offset, line),
            .antigravity => try self.antigravity.apply(root, number, line),
            .codex => {
                const parsed_record = ParsedRecord.init(root, number, line);
                try parser.apply(parsed_record);
                try self.facts.apply(self.allocator, self.trace, parsed_record, parser.turnIndex());
            },
            .none => unreachable,
        }
    }

    fn parseRecord(
        self: LineSinks,
        scratch: *ParseScratch,
        state: *SourceState,
        line: []const u8,
        number: usize,
    ) !?std.json.ObjectMap {
        const parsed = scratch.parse(line) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                try appendMalformedWarning(self.allocator, self.trace, number);
                break :blk null;
            },
        };
        if (parsed) |root| return root;
        if (state.decided == .antigravity) {
            self.antigravity.endToolBatch();
        } else if (state.pending.items.len > 0) {
            const pending = state.pending.items;
            pending[pending.len - 1].gap_after = true;
        }
        return null;
    }

    fn replay(self: LineSinks, parser: anytype, state: *SourceState) !void {
        var scratch = ParseScratch.init(self.allocator);
        defer scratch.deinit();
        for (state.pending.items) |pending| {
            defer scratch.reset();
            const root = (try scratch.parse(pending.bytes)).?;
            try self.apply(
                parser,
                state.decided.?,
                root,
                pending.number,
                pending.end_offset,
                pending.bytes,
            );
            if (pending.gap_after and state.decided == .antigravity) {
                self.antigravity.endToolBatch();
            }
        }
        for (state.pending.items) |pending| self.allocator.free(pending.bytes);
        state.pending.clearRetainingCapacity();
    }
};

fn parseSessionLines(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    reader: *std.Io.Reader,
    context: anytype,
    comptime visit: anytype,
    metrics: *StreamMetrics,
    parser: anytype,
    pi_parser: *PiParser,
    claude: *claude_parser.ClaudeParser,
    antigravity: *antigravity_parser.AntigravityParser,
    options: TraceParseOptions,
) !TraceSource {
    var facts: SessionFacts = .{};
    defer facts.deinit(allocator);
    var state = SourceState{
        .prefix_only = options.discovery_prefix,
        .incomplete = options.discovery_prefix_exhausted and !options.discovery_object_free_eof,
    };
    defer state.deinit(allocator);
    const sinks = LineSinks{
        .allocator = allocator,
        .trace = trace,
        .facts = &facts,
        .pi_parser = pi_parser,
        .claude = claude,
        .antigravity = antigravity,
    };
    var scratch = ParseScratch.init(allocator);
    defer scratch.deinit();
    var line_end_offset: usize = 0;
    var prefix_exhausted = false;
    var lines = try jsonl_stream.Stream.init(allocator, reader, .{});
    defer lines.deinit();
    while (try lines.next()) |record| {
        defer scratch.reset();
        try visit(context, record.bytes, record.number);
        line_end_offset +|= record.bytes.len + 1;
        if (!claude_parser.withinPrefix(record.number, line_end_offset)) prefix_exhausted = true;
        const line = std.mem.trim(u8, record.bytes, " \t\r\n");
        if (line.len == 0) continue;
        if (state.decided == .codex and state.codex_vote and
            try parser.skipsLine(scratch.arena.allocator(), line, &facts)) continue;
        state.saw_line = true;
        const root = try sinks.parseRecord(&scratch, &state, line, record.number) orelse continue;
        state.saw_record = true;
        try dispatchParsedLine(
            allocator,
            &state,
            sinks,
            parser,
            root,
            record.number,
            line_end_offset,
            line,
        );
    }
    if (state.decided == null and state.pending.items.len > 0) {
        state.decided = .codex;
        try sinks.replay(parser, &state);
    }
    return finishParsedLines(trace, &state, metrics, &lines, prefix_exhausted);
}

fn finishParsedLines(
    trace: *CanonicalSessionTrace,
    state: *const SourceState,
    metrics: *StreamMetrics,
    lines: *const jsonl_stream.Stream,
    prefix_exhausted: bool,
) !TraceSource {
    metrics.* = .{
        .bytes_read = lines.bytes_read,
        .lines_seen = lines.line_number,
        .prefix_exhausted = prefix_exhausted,
    };
    return resolveFinalSource(trace, state);
}

fn dispatchParsedLine(
    allocator: std.mem.Allocator,
    state: *SourceState,
    sinks: LineSinks,
    parser: anytype,
    root: std.json.ObjectMap,
    number: usize,
    end_offset: usize,
    line: []const u8,
) !void {
    const line_signature = claude_parser.signature(root, number);
    if (state.decided == null) {
        const within = claude_parser.withinPrefix(number, end_offset);
        if (line_signature == .neutral and within) {
            try state.buffer(allocator, line, number, end_offset);
            return;
        }
        state.decide(if (within) line_signature else .neutral);
        try sinks.replay(parser, state);
    }
    try state.admit(line_signature);
    try sinks.apply(parser, state.decided.?, root, number, end_offset, line);
}

fn resolveFinalSource(trace: *CanonicalSessionTrace, state: *const SourceState) !TraceSource {
    if (state.decided == null and state.incomplete) return .none;
    if (state.decided == null and !state.saw_record and
        antigravity_parser.PathIdentity.read(trace.session.path).canonical_layout)
    {
        trace.source_unparsed = true;
        return .antigravity;
    }
    trace.source_unparsed = state.decided == null and state.saw_line;
    return state.source();
}

const SessionFacts = struct {
    metadata: PrimaryMetadata = .{},
    workers: WorkerGraphParser = .{},

    fn deinit(self: *SessionFacts, allocator: std.mem.Allocator) void {
        self.metadata.deinit(allocator);
        self.workers.deinit(allocator);
    }

    fn apply(
        self: *SessionFacts,
        allocator: std.mem.Allocator,
        trace: *CanonicalSessionTrace,
        record: ParsedRecord,
        turn_index: ?usize,
    ) !void {
        if (record.isState()) return;
        if (sessionMetaObject(record)) |meta| {
            try applyPrimarySessionMeta(allocator, trace, meta, &self.metadata, record);
        }
        if (turnContextObject(record)) |ctx| {
            try applySessionContextFields(allocator, &trace.session, ctx);
        }
        const ordinal_valid = try validatePaginatedRecordOrdinal(
            allocator,
            trace,
            self.metadata.boundary,
            record,
        );
        try self.workers.apply(
            allocator,
            trace,
            record,
            turn_index,
            self.metadata.boundary,
            ordinal_valid,
        );
    }
};

pub fn isCodexModeledRecord(root: std.json.ObjectMap) bool {
    if (stringField(root, "record_type")) |record_type| {
        return std.mem.eql(u8, record_type, "state");
    }
    if (root.get("type")) |value| {
        const entry_type = switch (value) {
            .string => |text| text,
            else => return false,
        };
        return modeledCodexKind(root, entry_type) != null;
    }
    if (root.get("payload")) |value| {
        const payload = switch (value) {
            .object => |object| object,
            else => return false,
        };
        return std.mem.eql(u8, stringField(payload, "type") orelse "", "session_meta");
    }
    if (root.get("id") != null and root.get("timestamp") != null) return true;
    if (root.get("call_id") != null) {
        return (root.get("arguments") != null and root.get("name") != null) or
            root.get("output") != null;
    }
    if (root.get("role") != null and root.get("content") != null) return true;
    return root.get("encrypted_content") != null;
}

const CodexKind = enum {
    session_meta,
    turn_context,
    compacted,
    event_msg,
    response_item,
    function_call,
    custom_tool_call,
    function_call_output,
    custom_tool_call_output,
    message,
    reasoning,
    token_usage_record,
};

fn modeledCodexKind(root: std.json.ObjectMap, entry_type: []const u8) ?CodexKind {
    const kind = std.meta.stringToEnum(CodexKind, entry_type) orelse return null;
    const modeled = switch (kind) {
        .turn_context, .compacted => true,
        .message => root.get("role") != null and root.get("content") != null,
        .reasoning => root.get("summary") != null or root.get("encrypted_content") != null,
        .session_meta,
        .event_msg,
        .response_item,
        .token_usage_record,
        => objectField(root, "payload") != null,
        .function_call,
        .custom_tool_call,
        .function_call_output,
        .custom_tool_call_output,
        => stringField(root, "call_id") != null,
    };
    return if (modeled) kind else null;
}

fn sessionMetaObject(record: ParsedRecord) ?std.json.ObjectMap {
    if (record.root_type) |entry_type| {
        return if (std.mem.eql(u8, entry_type, "session_meta")) record.payload else null;
    }
    if (record.payload) |payload| {
        const is_meta = std.mem.eql(u8, stringField(payload, "type") orelse "", "session_meta");
        return if (is_meta) payload else null;
    }
    const legacy_meta = record.root.get("id") != null and record.root.get("timestamp") != null;
    return if (legacy_meta) record.root else null;
}

fn turnContextObject(record: ParsedRecord) ?std.json.ObjectMap {
    const entry_type = record.root_type orelse return null;
    if (!std.mem.eql(u8, entry_type, "turn_context")) return null;
    return record.payload orelse record.root;
}

pub fn isPiStandaloneEntry(root: std.json.ObjectMap) bool {
    if (isPiSessionHeader(root)) return true;
    const entry_type = stringField(root, "type") orelse return false;
    if (std.mem.eql(u8, entry_type, "message")) {
        const message = objectField(root, "message") orelse return false;
        return stringField(message, "role") != null;
    }
    return oneOfString(entry_type, &.{
        "model_change", "thinking_level_change", "session_info",
        "compaction",   "branch_summary",        "custom_message",
        "context_edit",
    });
}

const PiTurnState = struct {
    status: TurnStatus = .ongoing,
    reason: []const u8 = "pi_user_message",
};

const PiEntryContext = struct {
    turn_index: ?usize = null,
    settings_index: ?usize = null,
    entry_index: ?usize = null,
};

const PiEntry = struct {
    parent: ?usize,
    turn_index: ?usize,
};

const PiSettings = struct {
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
};

/// Pi is an append-only tree. Keep all physical entries, attributing each to
/// its nearest user ancestor instead of whichever branch was read most recently.
/// Summary parsing retains only this lineage index and compact turn status.
const PiParser = struct {
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    options: TraceParseOptions,
    summary: bool,
    header_seen: bool = false,
    version: i64 = 1,
    entry_contexts: std.StringHashMapUnmanaged(PiEntryContext) = .empty,
    entries: std.ArrayList(PiEntry) = .empty,
    turn_states: std.ArrayList(PiTurnState) = .empty,
    previous_context: PiEntryContext = .{},
    settings: std.ArrayList(PiSettings) = .empty,
    metadata_arena: std.heap.ArenaAllocator,
    tool_lookup: ToolLookup,

    fn init(
        allocator: std.mem.Allocator,
        trace: *CanonicalSessionTrace,
        options: TraceParseOptions,
        summary: bool,
    ) PiParser {
        return .{
            .allocator = allocator,
            .trace = trace,
            .options = options,
            .summary = summary,
            .metadata_arena = std.heap.ArenaAllocator.init(allocator),
            .tool_lookup = .{ .enabled = options.max_tools == null },
        };
    }

    fn deinit(self: *PiParser) void {
        var keys = self.entry_contexts.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.entry_contexts.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.turn_states.deinit(self.allocator);
        self.tool_lookup.deinit(self.allocator);
        self.settings.deinit(self.allocator);
        self.metadata_arena.deinit();
    }

    fn apply(self: *PiParser, record: ParsedRecord) !void {
        if (!self.header_seen) {
            try self.applyHeader(record);
            try self.appendOccurrence(record, null);
            return;
        }
        try applySessionTimestamp(self.allocator, &self.trace.session, record.timestamp);
        var context = self.parentContext(record.root);
        const entry_type = record.root_type orelse "unknown";
        if (std.mem.eql(u8, entry_type, "message")) {
            if (objectField(record.root, "message")) |message| {
                if (std.mem.eql(u8, stringField(message, "role") orelse "", "assistant")) {
                    try self.updateSettings(&context, .{
                        .model = stringField(message, "model"),
                        .provider = stringField(message, "provider"),
                    });
                }
                context.turn_index = try self.applyMessage(record, message, context);
            }
        } else {
            try self.applyMetadata(record, &context);
        }
        try self.rememberEntry(record, context);
        try self.appendOccurrence(record, context.turn_index);
    }

    fn applyHeader(self: *PiParser, record: ParsedRecord) !void {
        std.debug.assert(isPiSessionHeader(record.root));
        if (self.options.include_token_events) return error.PiCumulativeTokenEventsUnavailable;
        self.header_seen = true;
        self.version = intField(record.root, "version") orelse 1;
        const session = &self.trace.session;
        session.source_format = .pi_session_jsonl;
        const id = stringField(record.root, "id").?;
        try replaceOpt(self.allocator, &session.session_id, id);
        try replaceOpt(self.allocator, &session.root_session_id, id);
        try replaceOpt(self.allocator, &session.originator, "pi");
        if (stringField(record.root, "cwd")) |cwd| {
            try replaceOpt(self.allocator, &session.cwd, cwd);
        }
        try applySessionTimestamp(self.allocator, session, record.timestamp);
        // parentSession is a file path, not a worker/session identifier.
        if (self.version > 3) {
            try self.warn(record, "future Pi version interpreted using known tree fields");
        }
    }

    fn parentContext(self: *const PiParser, root: std.json.ObjectMap) PiEntryContext {
        if (self.version < 2) return self.previous_context;
        const parent_id = stringField(root, "parentId") orelse return .{};
        return self.entry_contexts.get(parent_id) orelse .{};
    }

    fn settingsAt(self: *const PiParser, context: PiEntryContext) PiSettings {
        return if (context.settings_index) |index| self.settings.items[index] else .{};
    }

    fn updateSettings(self: *PiParser, context: *PiEntryContext, updates: PiSettings) !void {
        var settings = self.settingsAt(context.*);
        var changed = false;
        inline for (.{ "model", "provider", "reasoning_effort" }) |field| {
            if (@field(updates, field)) |value| {
                const previous = @field(settings, field);
                if (previous == null or !std.mem.eql(u8, previous.?, value)) {
                    @field(settings, field) = try self.metadata_arena.allocator().dupe(u8, value);
                    changed = true;
                }
            }
        }
        if (!changed) return;
        try self.settings.append(self.allocator, settings);
        context.settings_index = self.settings.items.len - 1;
    }

    fn rememberEntry(self: *PiParser, record: ParsedRecord, inherited: PiEntryContext) !void {
        var context = inherited;
        if (self.version >= 2) {
            context.entry_index = self.entries.items.len;
            try self.entries.append(self.allocator, .{
                .parent = inherited.entry_index,
                .turn_index = inherited.turn_index,
            });
        }
        self.previous_context = context;
        const id = stringField(record.root, "id") orelse return;
        if (self.entry_contexts.getPtr(id)) |existing| {
            existing.* = context;
            try self.warn(record, "duplicate Pi entry ID; latest occurrence owns descendants");
            return;
        }
        const owned_id = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned_id);
        try self.entry_contexts.put(self.allocator, owned_id, context);
    }

    fn newTurn(self: *PiParser, record: ParsedRecord, context: PiEntryContext) !usize {
        const index = self.turn_states.items.len;
        try self.turn_states.append(self.allocator, .{});
        if (self.summary) return index;
        var current: ?usize = null;
        const full_index = try startTurn(
            self.allocator,
            self.trace,
            self.trace.session.path,
            &current,
            stringField(record.root, "id"),
            record.timestamp,
        );
        std.debug.assert(full_index == index);
        const turn = &self.trace.turns.items[index];
        const settings = self.settingsAt(context);
        turn.cwd = try dupOpt(self.allocator, self.trace.session.cwd);
        turn.model = try dupOpt(self.allocator, settings.model);
        turn.reasoning_effort = try dupOpt(self.allocator, settings.reasoning_effort);
        return index;
    }

    fn applyMessage(
        self: *PiParser,
        record: ParsedRecord,
        message: std.json.ObjectMap,
        context: PiEntryContext,
    ) !?usize {
        const parent_turn = context.turn_index;
        const role = stringField(message, "role") orelse return parent_turn;
        if (std.mem.eql(u8, role, "user")) {
            if (parent_turn) |index| {
                if (self.turn_states.items[index].status == .ongoing) {
                    try self.setStatus(index, .aborted, "pi_superseded_turn", record.timestamp);
                }
            }
            const index = try self.newTurn(record, context);
            const prompt_text = try messageTextAlloc(self.allocator, message);
            errdefer self.allocator.free(prompt_text);
            try recordPromptExcerpt(self.allocator, &self.trace.session, prompt_text);
            if (!self.summary and self.options.include_message_bodies) {
                const turn = &self.trace.turns.items[index];
                turn.user_preview = try previewAlloc(self.allocator, prompt_text);
                turn.user_message = prompt_text;
            } else {
                self.allocator.free(prompt_text);
            }
            return index;
        }
        if (!oneOfString(role, &.{ "assistant", "toolResult", "bashExecution" })) {
            return parent_turn;
        }
        const index = parent_turn orelse try self.newTurn(record, context);
        if (std.mem.eql(u8, role, "assistant")) {
            if (!self.summary) {
                const settings = self.settingsAt(context);
                const turn = &self.trace.turns.items[index];
                try replaceNullable(self.allocator, &turn.model, settings.model);
                try replaceNullable(
                    self.allocator,
                    &turn.reasoning_effort,
                    settings.reasoning_effort,
                );
            }
            try self.applyAssistant(record, message, index);
        } else if (std.mem.eql(u8, role, "toolResult")) {
            if (!self.summary) try self.applyToolResult(record, message, index);
        } else {
            if (!self.summary) try self.applyBashExecution(record, message, index);
            if (parent_turn == null) {
                try self.setStatus(index, .complete, "pi_shell_execution", record.timestamp);
            }
        }
        return index;
    }

    fn applyMetadata(self: *PiParser, record: ParsedRecord, context: *PiEntryContext) !void {
        const entry_type = record.root_type orelse return;
        const session = &self.trace.session;
        if (std.mem.eql(u8, entry_type, "model_change")) {
            try self.updateSettings(context, .{
                .model = stringField(record.root, "modelId"),
                .provider = stringField(record.root, "provider"),
            });
        } else if (std.mem.eql(u8, entry_type, "thinking_level_change")) {
            try self.updateSettings(context, .{
                .reasoning_effort = stringField(record.root, "thinkingLevel"),
            });
        } else if (std.mem.eql(u8, entry_type, "session_info")) {
            const name = stringField(record.root, "name");
            const nonempty_name = if (name) |value|
                if (std.mem.trim(u8, value, " \t\r\n").len > 0) value else null
            else
                null;
            try replaceNullable(self.allocator, &session.thread_name, nonempty_name);
        } else if (std.mem.eql(u8, entry_type, "compaction")) {
            if (!self.summary) {
                if (context.turn_index) |index| self.trace.turns.items[index].has_compaction = true;
            }
        }
    }

    fn applyAssistant(
        self: *PiParser,
        record: ParsedRecord,
        message: std.json.ObjectMap,
        turn_index: usize,
    ) !void {
        if (stringField(message, "model")) |model| {
            try replaceOpt(self.allocator, &self.trace.session.model, model);
            if (!self.summary) {
                try replaceOpt(self.allocator, &self.trace.turns.items[turn_index].model, model);
            }
        }
        if (stringField(message, "provider")) |provider| {
            try replaceOpt(self.allocator, &self.trace.session.model_provider, provider);
        }
        try self.applyUsage(record, message, turn_index);
        const state = piAssistantStatus(stringField(message, "stopReason") orelse "");
        try self.setStatus(turn_index, state.status, state.reason, record.timestamp);
        if (self.summary) return;
        const turn = &self.trace.turns.items[turn_index];
        if (stringField(message, "errorMessage")) |error_message| {
            try replaceOpt(self.allocator, &turn.@"error", error_message);
            if (state.status == .aborted) {
                try replaceOpt(self.allocator, &turn.aborted_reason, error_message);
            }
        }
        if (self.options.include_message_bodies) {
            const text = try messageTextAlloc(self.allocator, message);
            defer self.allocator.free(text);
            if (text.len > 0) {
                try attachAssistantMessage(self.allocator, turn, text, record.line_number);
            }
        }
        try self.declareTools(record, message, turn_index);
    }

    fn setStatus(
        self: *PiParser,
        turn_index: usize,
        status: TurnStatus,
        reason: []const u8,
        timestamp: ?[]const u8,
    ) !void {
        self.turn_states.items[turn_index] = .{ .status = status, .reason = reason };
        if (self.summary) return;
        const turn = &self.trace.turns.items[turn_index];
        turn.status = status;
        try replaceOpt(self.allocator, &turn.status_reason, reason);
        if (status == .ongoing) {
            freeOpt(self.allocator, turn.completed_at);
            turn.completed_at = null;
        } else if (timestamp) |value| {
            try replaceOpt(self.allocator, &turn.completed_at, value);
        }
    }

    fn applyUsage(
        self: *PiParser,
        record: ParsedRecord,
        message: std.json.ObjectMap,
        turn_index: usize,
    ) !void {
        const raw_usage = objectField(message, "usage") orelse {
            if (message.get("usage") != null) {
                try self.warn(record, "invalid Pi usage object; totals cover observed fields only");
            }
            return;
        };
        const usage = PiUsage.read(raw_usage);
        var valid = usage.valid;
        valid = addPiUsage(&self.trace.session, usage) and valid;
        if (!self.summary) {
            valid = addPiUsage(&self.trace.turns.items[turn_index], usage) and valid;
        }
        if (!valid) {
            try self.warn(
                record,
                "incomplete or invalid Pi usage; totals cover observed fields only",
            );
        }
    }

    fn declareTools(
        self: *PiParser,
        record: ParsedRecord,
        message: std.json.ObjectMap,
        turn_index: usize,
    ) !void {
        const content = message.get("content") orelse return;
        const parts = valueArray(content) orelse return;
        for (parts.items) |part| {
            const call = valueObject(part) orelse continue;
            if (!std.mem.eql(u8, stringField(call, "type") orelse "", "toolCall")) continue;
            try self.declareTool(record, call, turn_index);
        }
    }

    fn declareTool(
        self: *PiParser,
        record: ParsedRecord,
        call: std.json.ObjectMap,
        turn_index: usize,
    ) !void {
        const id = stringField(call, "id") orelse return;
        if (self.tool_lookup.find(self.trace, id) != null) return;
        if (self.trace.omitted_tool_call_ids.contains(id)) return;
        const name = stringField(call, "name") orelse "unknown";
        var tool = try initToolRecord(self.allocator, self.trace, turn_index, id);
        var owned = true;
        errdefer if (owned) tool.deinit(self.allocator);
        tool.started_at = try dupOpt(self.allocator, record.timestamp);
        tool.tool_name = try self.allocator.dupe(u8, name);
        tool.kind = piToolKind(name);
        tool.namespace = if (stringField(call, "namespace")) |namespace|
            try self.allocator.dupe(u8, namespace)
        else
            try namespaceFromName(self.allocator, name);
        if (call.get("arguments")) |arguments| {
            tool.arguments_json = try stringifyJsonValue(self.allocator, arguments);
            try parseExecArgsIntoRecord(self.allocator, &tool, tool.arguments_json.?);
        }
        try extractCodexToolFileOps(self.allocator, &tool, name);
        if (tool.cwd == null) tool.cwd = try dupOpt(self.allocator, self.trace.session.cwd);
        tool.lifecycle_status = .declared;
        tool.declared_line = @intCast(record.line_number);
        try self.trace.tools.append(self.allocator, tool);
        owned = false;
        try self.tool_lookup.remember(self.allocator, self.trace);
        self.trace.turns.items[turn_index].tool_count += 1;
        try retainNewestTools(self.allocator, self.trace, self.options.max_tools);
    }

    fn applyToolResult(
        self: *PiParser,
        record: ParsedRecord,
        message: std.json.ObjectMap,
        turn_index: usize,
    ) !void {
        const id = stringField(message, "toolCallId") orelse return;
        const index = self.tool_lookup.find(self.trace, id) orelse blk: {
            if (self.trace.omitted_tool_call_ids.contains(id)) return;
            try inferToolRecord(
                self.allocator,
                self.trace,
                &self.tool_lookup,
                turn_index,
                id,
                record.timestamp,
                self.options.max_tools,
            );
            break :blk self.tool_lookup.find(self.trace, id) orelse return;
        };
        const tool = &self.trace.tools.items[index];
        if (stringField(message, "toolName")) |name| {
            try replaceOpt(self.allocator, &tool.tool_name, name);
            tool.kind = piToolKind(name);
            if (tool.declared_line == null) {
                try extractCodexToolFileOps(self.allocator, tool, name);
            }
        }
        const output = try messageTextAlloc(self.allocator, message);
        freeOpt(self.allocator, tool.output_text);
        tool.output_text = output;
        if (record.timestamp) |timestamp| {
            try replaceOpt(self.allocator, &tool.completed_at, timestamp);
        }
        tool.finalized_line = @intCast(record.line_number);
        tool.duration_ms = intField(message, "durationMs");
        if (objectField(message, "details")) |details| {
            tool.exit_code = intField(details, "exitCode");
            if (tool.duration_ms == null) tool.duration_ms = intField(details, "durationMs");
        }
        tool.lifecycle_status = if (boolField(message, "isError") orelse false)
            .failed
        else
            completedToolStatus(tool.exit_code, null);
    }

    fn applyBashExecution(
        self: *PiParser,
        record: ParsedRecord,
        message: std.json.ObjectMap,
        turn_index: usize,
    ) !void {
        const id = try self.allocator.print("pi-bash-{d}", .{record.line_number});
        defer self.allocator.free(id);
        var tool = try initToolRecord(self.allocator, self.trace, turn_index, id);
        var owned = true;
        errdefer if (owned) tool.deinit(self.allocator);
        tool.kind = .exec_command;
        tool.tool_name = try self.allocator.dupe(u8, "bash");
        tool.started_at = try dupOpt(self.allocator, record.timestamp);
        tool.completed_at = try dupOpt(self.allocator, record.timestamp);
        tool.command_text = try dupOpt(self.allocator, stringField(message, "command"));
        tool.output_text = try dupOpt(self.allocator, stringField(message, "output"));
        tool.cwd = try dupOpt(self.allocator, self.trace.session.cwd);
        tool.exit_code = intField(message, "exitCode");
        tool.lifecycle_status = if (boolField(message, "cancelled") orelse false)
            .failed
        else
            completedToolStatus(tool.exit_code, null);
        tool.declared_line = @intCast(record.line_number);
        tool.finalized_line = @intCast(record.line_number);
        try self.trace.tools.append(self.allocator, tool);
        owned = false;
        try self.tool_lookup.remember(self.allocator, self.trace);
        self.trace.turns.items[turn_index].tool_count += 1;
        try retainNewestTools(self.allocator, self.trace, self.options.max_tools);
    }

    fn appendOccurrence(self: *PiParser, record: ParsedRecord, turn_index: ?usize) !void {
        if (self.summary or !self.options.include_occurrences) return;
        const entry_type = record.root_type orelse "unknown";
        const message = if (std.mem.eql(u8, entry_type, "message"))
            objectField(record.root, "message")
        else
            null;
        const role = if (message) |value| stringField(value, "role") else null;
        var occurrence = try TraceOccurrence.init(
            self.allocator,
            self.trace.session.path,
            record.line_number,
            self.trace.occurrences.items.len,
            if (turn_index) |index| @intCast(index + 1) else null,
            entry_type,
            role,
            role,
            null,
            false,
        );
        errdefer occurrence.deinit(self.allocator);
        occurrence.format = .pi_session_jsonl;
        occurrence.private = piMessageOnlyThinking(record.root);
        occurrence.timestamp = try dupOpt(self.allocator, record.timestamp);
        if (message) |value| {
            occurrence.text = try messageTextAlloc(self.allocator, value);
        } else if (std.mem.eql(u8, entry_type, "custom_message")) {
            occurrence.text = try messageTextAlloc(self.allocator, record.root);
        } else if (oneOfString(entry_type, &.{ "compaction", "branch_summary" })) {
            occurrence.text = try dupOpt(self.allocator, stringField(record.root, "summary"));
        }
        occurrence.message_visible = if (role) |value|
            oneOfString(value, &.{ "user", "assistant" }) and
                (if (occurrence.text) |text| text.len > 0 else false)
        else
            false;
        if (self.options.include_occurrence_payloads) {
            occurrence.payload_json = try piPayloadJsonAlloc(self.allocator, record.root);
        }
        if (self.options.include_raw) {
            occurrence.raw_json = try self.allocator.dupe(u8, record.line);
        }
        try self.trace.occurrences.append(self.allocator, occurrence);
    }

    fn markActiveBranch(self: *PiParser) void {
        if (self.version < 2) return;
        for (self.trace.turns.items) |*turn| turn.is_active_branch = false;
        var cursor = self.previous_context.entry_index;
        var remaining = self.entries.items.len;
        while (cursor) |index| {
            const entry = self.entries.items[index];
            if (!self.summary) {
                if (entry.turn_index) |turn| self.trace.turns.items[turn].is_active_branch = true;
            }
            std.debug.assert(entry.parent == null or entry.parent.? < index);
            cursor = entry.parent;
            remaining -= 1;
        }
        self.trace.session.has_non_linear_branches = remaining != 0;
    }

    fn finish(self: *PiParser, io: std.Io, source_mtime_ns: i128) !void {
        self.markActiveBranch();
        const as_of_ns = self.options.as_of_ns orelse nowRealtimeNs(io);
        const age_secs = @divTrunc(as_of_ns - source_mtime_ns, std.time.ns_per_s);
        const fresh = age_secs <= self.options.ongoing_threshold_secs;
        for (self.turn_states.items, 0..) |state, index| {
            if (state.status != .ongoing) continue;
            const active_turn = self.previous_context.turn_index;
            const active = active_turn != null and active_turn.? == index;
            const reason = if (!active)
                "pi_inactive_branch"
            else if (fresh)
                "fresh_ongoing_turn"
            else
                "stale_ongoing_file";
            const status: TurnStatus = if (active and fresh) .ongoing else .aborted;
            try self.setStatus(index, status, reason, null);
            if (active and fresh) self.trace.session.is_ongoing = true;
        }
        const reason = if (self.turn_states.items.len == 0)
            "no_turns"
        else
            self.turn_states.items[
                self.previous_context.turn_index orelse self.turn_states.items.len - 1
            ].reason;
        try replaceOpt(self.allocator, &self.trace.session.status_reason, reason);
        const settings = self.settingsAt(self.previous_context);
        try replaceNullable(self.allocator, &self.trace.session.model, settings.model);
        try replaceNullable(self.allocator, &self.trace.session.model_provider, settings.provider);
        self.trace.session.turn_count = @intCast(self.turn_states.items.len);
        for (self.trace.tools.items) |*tool| {
            if (tool.lifecycle_status == .declared) tool.lifecycle_status = .unresolved;
        }
    }

    fn warn(self: *PiParser, record: ParsedRecord, description: []const u8) !void {
        const warning = try self.allocator.print(
            "{s}:{d}: {s}",
            .{ self.trace.session.path, record.line_number, description },
        );
        errdefer self.allocator.free(warning);
        try self.trace.warnings.append(self.allocator, warning);
    }
};

fn piMessageOnlyThinking(root: std.json.ObjectMap) bool {
    const message = objectField(root, "message") orelse return false;
    if (!std.mem.eql(u8, stringField(message, "role") orelse "", "assistant")) return false;
    const content = message.get("content") orelse return false;
    const parts = valueArray(content) orelse return false;
    if (parts.items.len == 0) return false;
    for (parts.items) |part| {
        const block = valueObject(part) orelse return false;
        if (!std.mem.eql(u8, stringField(block, "type") orelse "", "thinking")) return false;
    }
    return true;
}

/// Payload is a public projection; only explicit raw_json retains thinking.
/// Shallow containers borrow parsed values until serialization, preserving the
/// persisted entry identity without copying or rewriting its private blocks.
fn piPayloadJsonAlloc(allocator: std.mem.Allocator, root: std.json.ObjectMap) !?[]u8 {
    if (piMessageOnlyThinking(root)) return null;
    const message = objectField(root, "message") orelse
        return try stringifyJsonValue(allocator, .{ .object = root });
    if (!std.mem.eql(u8, stringField(message, "role") orelse "", "assistant")) {
        return try stringifyJsonValue(allocator, .{ .object = root });
    }
    const content = message.get("content") orelse
        return try stringifyJsonValue(allocator, .{ .object = root });
    const parts = valueArray(content) orelse
        return try stringifyJsonValue(allocator, .{ .object = root });
    var public_parts = std.json.Array.init(allocator);
    defer public_parts.deinit();
    var public_blocks: std.ArrayList(std.json.ObjectMap) = .empty;
    defer {
        for (public_blocks.items) |*block| block.deinit(allocator);
        public_blocks.deinit(allocator);
    }
    for (parts.items) |part| {
        if (valueObject(part)) |block| {
            if (std.mem.eql(u8, stringField(block, "type") orelse "", "thinking")) continue;
            if (block.get("thoughtSignature") != null) {
                var public_block = try piObjectCopy(allocator, block);
                var owned = true;
                errdefer if (owned) public_block.deinit(allocator);
                _ = public_block.orderedRemove("thoughtSignature");
                try public_blocks.append(allocator, public_block);
                owned = false;
                try public_parts.append(.{ .object = public_block });
                continue;
            }
        }
        try public_parts.append(part);
    }
    var public_message = try piObjectCopy(allocator, message);
    defer public_message.deinit(allocator);
    try public_message.put(allocator, "content", .{ .array = public_parts });
    var public_root = try piObjectCopy(allocator, root);
    defer public_root.deinit(allocator);
    try public_root.put(allocator, "message", .{ .object = public_message });
    return try stringifyJsonValue(allocator, .{ .object = public_root });
}

fn piObjectCopy(allocator: std.mem.Allocator, source: std.json.ObjectMap) !std.json.ObjectMap {
    var copy: std.json.ObjectMap = .empty;
    errdefer copy.deinit(allocator);
    var fields = source.iterator();
    while (fields.next()) |field| try copy.put(allocator, field.key_ptr.*, field.value_ptr.*);
    return copy;
}

fn piAssistantStatus(stop_reason: []const u8) PiTurnState {
    if (std.mem.eql(u8, stop_reason, "stop")) {
        return .{ .status = .complete, .reason = "pi_stop" };
    }
    if (std.mem.eql(u8, stop_reason, "length")) {
        return .{ .status = .complete, .reason = "pi_length" };
    }
    if (std.mem.eql(u8, stop_reason, "error")) {
        return .{ .status = .@"error", .reason = "pi_error" };
    }
    if (std.mem.eql(u8, stop_reason, "aborted")) {
        return .{ .status = .aborted, .reason = "pi_aborted" };
    }
    return .{ .status = .ongoing, .reason = "pi_request_incomplete" };
}

fn piToolKind(name: []const u8) ToolKind {
    if (oneOfString(name, &.{ "bash", "powershell" })) return .exec_command;
    return kindFromName(name);
}

const PiUsage = struct {
    input_tokens: ?i64 = null,
    cached_input_tokens: ?i64 = null,
    output_tokens: ?i64 = null,
    reasoning_output_tokens: ?i64 = null,
    total_tokens: ?i64 = null,
    valid: bool = true,

    fn read(raw: std.json.ObjectMap) PiUsage {
        var usage = PiUsage{
            .input_tokens = piCounter(raw, "input"),
            .cached_input_tokens = piCounter(raw, "cacheRead"),
            .output_tokens = piCounter(raw, "output"),
            .reasoning_output_tokens = piCounter(raw, "reasoning"),
            .total_tokens = piCounter(raw, "totalTokens"),
        };
        const cache_write = piCounter(raw, "cacheWrite");
        usage.valid = usage.input_tokens != null and usage.cached_input_tokens != null and
            cache_write != null and usage.output_tokens != null and usage.total_tokens != null;
        if (raw.get("reasoning") != null and usage.reasoning_output_tokens == null) {
            usage.valid = false;
        }
        // Pi's input count excludes both cache categories. Canonical input
        // includes them; cacheRead is the reported cached subset of that input.
        const input_complete = usage.input_tokens != null and
            usage.cached_input_tokens != null and cache_write != null;
        if (input_complete) {
            const read_added = addPiCounter(&usage.input_tokens, usage.cached_input_tokens);
            const write_added = addPiCounter(&usage.input_tokens, cache_write);
            if (!read_added or !write_added) usage.input_tokens = null;
        } else {
            usage.input_tokens = null;
        }
        if (usage.output_tokens != null) {
            if (usage.reasoning_output_tokens) |reasoning| {
                if (reasoning > usage.output_tokens.?) usage.valid = false;
            }
        }
        if (usage.input_tokens == null) usage.valid = false;
        return usage;
    }
};

fn piCounter(raw: std.json.ObjectMap, key: []const u8) ?i64 {
    const raw_value = raw.get(key) orelse return null;
    if (raw_value == .float and @trunc(raw_value.float) != raw_value.float) return null;
    const value = intField(raw, key) orelse return null;
    return if (value >= 0) value else null;
}

fn addPiCounter(target: *?i64, value: ?i64) bool {
    if (value) |amount| target.* = std.math.add(i64, target.* orelse 0, amount) catch return false;
    return true;
}

fn addPiUsage(target: anytype, usage: PiUsage) bool {
    var valid = true;
    inline for (.{
        "input_tokens",            "cached_input_tokens", "output_tokens",
        "reasoning_output_tokens", "total_tokens",
    }) |field| {
        valid = addPiCounter(&@field(target, field), @field(usage, field)) and valid;
    }
    return valid;
}

const LegacyKind = enum { user, assistant, call, output };

fn legacyKind(root: std.json.ObjectMap) ?LegacyKind {
    if (root.contains("id") and root.contains("timestamp")) return null;
    if (root.contains("role") and root.contains("content")) {
        const role = stringField(root, "role") orelse return null;
        if (std.mem.eql(u8, role, "user")) return .user;
        if (std.mem.eql(u8, role, "assistant")) return .assistant;
        return null;
    }
    if (!root.contains("call_id")) return null;
    if (root.contains("arguments") and root.contains("name")) return .call;
    return if (root.contains("output")) .output else null;
}

fn isToolEvent(event_type: []const u8) bool {
    return std.mem.endsWith(u8, event_type, "_end") or
        std.mem.eql(u8, event_type, "patch_apply_begin");
}

const ToolPrefix = struct {
    parser: *const TraceParser,
    workers: *const WorkerGraphParser,

    pub fn canSkipBody(self: ToolPrefix, payload: fast_json.SummaryPayload) bool {
        const kind = payload.kind orelse return false;
        if (std.mem.eql(u8, kind, "item_completed")) return true;
        if (std.mem.eql(u8, kind, "reasoning")) return self.workers.pending.count() == 0;
        return self.canOmit(kind, payload.name, payload.call_id);
    }

    fn omittedTool(
        self: ToolPrefix,
        payload: fast_json.SummaryPayload,
        kind: []const u8,
    ) ?[]const u8 {
        const id = payload.call_id orelse payload.id orelse return null;
        return if (self.canOmit(kind, payload.name orelse "", id)) id else null;
    }

    fn canOmit(
        self: ToolPrefix,
        kind: []const u8,
        name: ?[]const u8,
        call_id: ?[]const u8,
    ) bool {
        if (oneOfString(kind, &spawn_declaration_kinds)) {
            if (kindFromName(name orelse return false) == .spawn_agent) return false;
            if (!self.parser.options.count_omitted_tools) return true;
        } else if (oneOfString(kind, &.{ "function_call_output", "custom_tool_call_output" })) {
            if (self.workers.pending.count() != 0 and
                self.workers.pending.contains(call_id orelse return false)) return false;
        } else return false;
        const trace = self.parser.trace;
        const id = call_id orelse return trace.tools.items.len == 0;
        return self.parser.tool_lookup.find(trace, id) == null;
    }
};

const TraceParser = struct {
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    options: TraceParseOptions,
    current_turn_index: ?usize = null,
    synthetic_turns: i64 = 0,
    saw_task_started: bool = false,
    seen_messages: MessageDigestMap,
    tool_lookup: ToolLookup,
    turn_ids: std.StringHashMapUnmanaged(usize) = .empty,
    indexed_turns: usize = 0,
    searched_once: usize = 0,
    searched_twice: usize = 0,

    const indexed_id_bytes_max = 128;

    /// Index the append-only prefix on demand, borrowing the turns' owned IDs.
    /// A duplicate, including a synthetic ID, still names its first occurrence.
    fn findTurn(self: *TraceParser, turn_id: ?[]const u8) !?usize {
        const id = turn_id orelse return null;
        // Leave room for the hash map's load factor and power-of-two u32 capacity.
        const indexed_turns_max = 1 << 30;
        return self.findTurnWithLimit(id, indexed_turns_max);
    }

    fn findTurnWithLimit(self: *TraceParser, id: []const u8, comptime limit: usize) !?usize {
        const turns = self.trace.turns.items;
        if (id.len > indexed_id_bytes_max) {
            for (turns, 0..) |turn, index| {
                if (std.mem.eql(u8, turn.turn_id, id)) return index;
            }
            return null;
        }
        if (self.turn_ids.get(id)) |index| return index;
        const offset = self.indexed_turns;
        const match: ?usize = for (turns[offset..], offset..) |turn, index| {
            if (index < self.searched_twice) {
                if (turn.turn_id.len <= indexed_id_bytes_max) {
                    const entry = try self.turn_ids.getOrPut(self.allocator, turn.turn_id);
                    if (!entry.found_existing) entry.value_ptr.* = index;
                }
                self.indexed_turns = index + 1;
            }
            if (std.mem.eql(u8, turn.turn_id, id)) break index;
        } else null;
        const end = @min(limit, if (match) |i| i + 1 else turns.len);
        self.searched_twice = @max(self.searched_twice, @min(self.searched_once, end));
        self.searched_once = @max(self.searched_once, end);
        return match;
    }

    fn turnIndex(self: *const TraceParser) ?usize {
        return self.current_turn_index;
    }

    fn skipsLine(
        self: *TraceParser,
        scratch: std.mem.Allocator,
        line: []const u8,
        facts: *const SessionFacts,
    ) !bool {
        if (self.options.include_occurrences and !self.options.sparse_occurrences) return false;
        const workers = &facts.workers;
        const filter: fast_json.SummaryScanFilter = if (self.options.prefixFull(self.trace))
            .codex_trace_tool_prefix
        else if (workers.pending.count() > 0)
            .codex_trace_no_occ_need_item
        else
            .codex_trace_no_occ;
        const tools = ToolPrefix{ .parser = self, .workers = workers };
        const scanned = fast_json.scanSummaryWithToolsLeaky(
            scratch,
            line,
            filter,
            tools,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        } orelse return false;
        if (facts.metadata.boundary.paginatedMinOrdinal()) |min| {
            if ((scanned.ordinal orelse return false) < min) return false;
        }
        const entry_type = scanned.root_type orelse return false;
        const kind = scanned.payload.kind orelse return false;
        const is_item_done = std.mem.eql(u8, entry_type, "event_msg") and
            std.mem.eql(u8, kind, "item_completed");
        const is_reasoning = std.mem.eql(u8, entry_type, "response_item") and
            workers.pending.count() == 0 and std.mem.eql(u8, kind, "reasoning");
        const omitted = if (filter == .codex_trace_tool_prefix and
            std.mem.eql(u8, entry_type, "response_item"))
            tools.omittedTool(scanned.payload, kind)
        else
            null;
        if (!is_item_done and !is_reasoning and omitted == null) return false;
        const ts = scanned.timestamp orelse scanned.payload.timestamp;
        try applySessionTimestamp(self.allocator, &self.trace.session, ts);
        if (!is_item_done) {
            const idx = try self.ensureAt(ts, scanned.payload.turn_id);
            if (omitted) |id| try self.options.omitTool(self.allocator, self.trace, idx, id);
        }
        if (self.options.include_occurrences) self.trace.occurrences_omitted += 1;
        return true;
    }

    fn ensure(self: *TraceParser, record: ParsedRecord, turn_id: ?[]const u8) !usize {
        return self.ensureAt(record.timestamp, turn_id);
    }

    fn ensureAt(self: *TraceParser, timestamp: ?[]const u8, turn_id: ?[]const u8) !usize {
        if (try self.findTurn(turn_id)) |idx| self.current_turn_index = idx;
        if (self.current_turn_index) |idx| return idx;
        return startSyntheticTurn(
            self.allocator,
            self.trace,
            self.trace.session.path,
            &self.current_turn_index,
            &self.synthetic_turns,
            timestamp,
        );
    }

    fn assignOccurrence(self: *TraceParser, occurrence_index: ?usize) void {
        const index = occurrence_index orelse return;
        const turn = self.current_turn_index orelse return;
        self.trace.occurrences.items[index].turn_index = self.trace.turns.items[turn].turn_index;
    }

    fn apply(self: *TraceParser, record: ParsedRecord) !void {
        const occurrence_index = if (self.options.include_occurrences)
            try appendOccurrence(self, record)
        else
            null;
        if (record.isState()) return;
        try applySessionTimestamp(self.allocator, &self.trace.session, record.timestamp);
        if (record.root_type) |entry_type| {
            try self.applyTyped(record, entry_type, occurrence_index);
        } else if (record.payload == null) {
            try self.applyLegacy(record);
            self.assignOccurrence(occurrence_index);
        }
    }

    fn applyTyped(
        self: *TraceParser,
        record: ParsedRecord,
        entry_type: []const u8,
        occurrence_index: ?usize,
    ) !void {
        const kind = modeledCodexKind(record.root, entry_type) orelse return;
        switch (kind) {
            .session_meta, .reasoning => return,
            .turn_context => {
                const idx = try self.ensure(record, null);
                const turn = &self.trace.turns.items[idx];
                try applyTurnContext(self.allocator, turn, record.payload orelse record.root);
            },
            .compacted => {
                const idx = try self.ensure(record, null);
                self.trace.turns.items[idx].has_compaction = true;
            },
            .event_msg => try self.applyEvent(record, record.payload.?, occurrence_index),
            .response_item,
            .message,
            .function_call,
            .custom_tool_call,
            .function_call_output,
            .custom_tool_call_output,
            => {
                const payload = if (kind == .response_item) record.payload.? else record.root;
                try applyResponseItem(self, payload, record.timestamp, record.line_number);
            },
            .token_usage_record => try self.usageRecord(record, record.payload.?, occurrence_index),
        }
        self.assignOccurrence(occurrence_index);
    }

    fn applyEvent(
        self: *TraceParser,
        record: ParsedRecord,
        payload: std.json.ObjectMap,
        occurrence_index: ?usize,
    ) !void {
        const event_type = stringField(payload, "type") orelse "";
        const kind = std.meta.stringToEnum(CodexEvent, event_type) orelse {
            if (isToolEvent(event_type)) try applyToolEvent(self, record, payload, event_type);
            return;
        };
        switch (kind) {
            .task_started => try self.start(record, payload),
            .user_message, .agent_message => {
                const msg = if (kind == .user_message)
                    codexUserEventText(payload) orelse return
                else
                    stringField(payload, "message") orelse stringField(payload, "text") orelse "";
                if (kind == .user_message) {
                    try recordPromptExcerpt(self.allocator, &self.trace.session, msg);
                }
                const idx = try self.ensure(record, stringField(payload, "turn_id"));
                if (!self.options.include_message_bodies) return;
                const turn = &self.trace.turns.items[idx];
                if (kind == .user_message) {
                    try replaceUserMessage(self.allocator, turn, msg);
                } else {
                    try attachAssistantMessage(self.allocator, turn, msg, record.line_number);
                }
            },
            .task_complete, .turn_aborted, .@"error" => {
                try self.complete(record, payload, event_type);
            },
            .token_count => try self.tokens(record, payload, occurrence_index),
            .thread_settings_applied => {
                try applyThreadSettings(self.allocator, &self.trace.session, payload);
            },
            .thread_name_updated => {
                const name = stringField(payload, "thread_name") orelse
                    stringField(payload, "name");
                const value = name orelse return;
                try replaceOpt(self.allocator, &self.trace.session.thread_name, value);
                if (self.current_turn_index) |idx| {
                    try replaceOpt(self.allocator, &self.trace.turns.items[idx].thread_name, value);
                }
            },
        }
    }

    fn start(self: *TraceParser, record: ParsedRecord, payload: std.json.ObjectMap) !void {
        self.saw_task_started = true;
        const idx = try startTurn(
            self.allocator,
            self.trace,
            self.trace.session.path,
            &self.current_turn_index,
            stringField(payload, "turn_id"),
            record.timestamp,
        );
        try replaceOpt(self.allocator, &self.trace.turns.items[idx].status_reason, "task_started");
    }

    fn complete(
        self: *TraceParser,
        record: ParsedRecord,
        payload: std.json.ObjectMap,
        event_type: []const u8,
    ) !void {
        const is_error = std.mem.eql(u8, event_type, "error");
        const is_task_error = std.mem.eql(u8, event_type, "task_complete") and
            taskCompleteHasError(payload);
        const idx = if (is_error)
            try self.ensure(record, stringField(payload, "turn_id"))
        else
            self.current_turn_index orelse return;
        const turn = &self.trace.turns.items[idx];
        const status: TurnStatus = if (is_error or is_task_error) .@"error" else status: {
            break :status if (std.mem.eql(u8, event_type, "turn_aborted")) .aborted else .complete;
        };
        const reason = if (is_task_error) "task_complete_error" else event_type;
        try completeTurn(self.allocator, turn, status, reason, record.timestamp, payload);
        if (status == .aborted) {
            const abort_reason = stringField(payload, "reason") orelse "turn_aborted";
            try replaceOpt(self.allocator, &turn.aborted_reason, abort_reason);
        } else if (is_error or is_task_error) {
            const message = try codexErrorTextAlloc(self.allocator, payload);
            freeOpt(self.allocator, turn.@"error");
            turn.@"error" = message;
        }
    }

    fn tokens(
        self: *TraceParser,
        record: ParsedRecord,
        payload: std.json.ObjectMap,
        occurrence_index: ?usize,
    ) !void {
        const idx = try self.ensure(record, stringField(payload, "turn_id"));
        applyTokenCount(&self.trace.turns.items[idx], &self.trace.session, payload);
        if (!self.options.include_token_events) return;
        var event = try tokenEvent(
            self.allocator,
            occurrence_index orelse return error.TokenEventOccurrenceMissing,
            self.trace.turns.items[idx].turn_index,
            self.trace.session,
            payload,
        );
        errdefer event.deinit(self.allocator);
        event.persisted_ordinal = record.ordinal();
        try self.trace.token_events.append(self.allocator, event);
    }

    /// A token_usage_record is the final usage of one model response. It yields
    /// one per-request token event and changes no turn, turn cursor or session
    /// counter; token_count maintains the counters.
    fn usageRecord(
        self: *TraceParser,
        record: ParsedRecord,
        payload: std.json.ObjectMap,
        occurrence_index: ?usize,
    ) !void {
        if (!self.options.include_token_events) return;
        var event = try usageRecordEvent(
            self.allocator,
            occurrence_index orelse return error.TokenEventOccurrenceMissing,
            try self.namedTurnIndex(stringField(payload, "turn_id")),
            self.trace.session,
            payload,
        );
        errdefer event.deinit(self.allocator);
        event.persisted_ordinal = record.ordinal();
        try self.trace.token_events.append(self.allocator, event);
    }

    /// Read-only turn attribution: the turn with this id, else the current turn,
    /// else none. Unlike `ensure`, it never moves the cursor or creates a turn.
    fn namedTurnIndex(self: *TraceParser, turn_id: ?[]const u8) !?i64 {
        const current = try self.findTurn(turn_id) orelse
            self.current_turn_index orelse return null;
        return self.trace.turns.items[current].turn_index;
    }

    fn applyLegacy(self: *TraceParser, record: ParsedRecord) !void {
        const root = record.root;
        const kind = legacyKind(root) orelse return;
        if (kind == .user or kind == .assistant) {
            return self.applyLegacyMessage(record, kind == .user);
        }
        const idx = try self.ensure(record, null);
        if (kind == .call) {
            try declareTool(
                self.allocator,
                self.trace,
                &self.tool_lookup,
                idx,
                root,
                record.timestamp,
                record.line_number,
                self.options,
            );
        } else {
            try finalizeToolOutput(
                self.allocator,
                self.trace,
                &self.tool_lookup,
                idx,
                root,
                "function_call_output",
                record.timestamp,
                record.line_number,
                self.options,
            );
        }
    }

    fn applyLegacyMessage(self: *TraceParser, record: ParsedRecord, is_user: bool) !void {
        if (is_user and
            !try recordCodexUserMessage(self.allocator, &self.trace.session, record.root)) return;
        const idx = if (is_user)
            try startSyntheticTurn(
                self.allocator,
                self.trace,
                self.trace.session.path,
                &self.current_turn_index,
                &self.synthetic_turns,
                record.timestamp,
            )
        else
            try self.ensure(record, null);
        const turn = &self.trace.turns.items[idx];
        if (self.options.include_message_bodies) {
            const text = try messageTextAlloc(self.allocator, record.root);
            defer self.allocator.free(text);
            if (is_user) {
                try attachUserMessage(self.allocator, turn, text);
            } else {
                try attachAssistantMessage(self.allocator, turn, text, record.line_number);
            }
        }
        if (!is_user) {
            try completeTurn(
                self.allocator,
                turn,
                .complete,
                "synthetic_message_boundary",
                record.timestamp,
                record.root,
            );
        }
    }
};

fn applySessionTimestamp(
    allocator: std.mem.Allocator,
    session: *SessionRecord,
    timestamp: ?[]const u8,
) !void {
    if (session.start_time == null) session.start_time = try dupOpt(allocator, timestamp);
    if (timestamp) |value| try replaceOpt(allocator, &session.end_time, value);
}

fn applyThreadSettings(
    allocator: std.mem.Allocator,
    session: *SessionRecord,
    payload: std.json.ObjectMap,
) !void {
    const settings = objectField(payload, "thread_settings") orelse return;
    if (stringField(settings, "model")) |value| try replaceOpt(allocator, &session.model, value);
    if (stringField(settings, "service_tier")) |value| {
        try replaceOpt(allocator, &session.service_tier, value);
    }
}

fn finalizeTrace(
    io: std.Io,
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    source_mtime_ns: i128,
    options: TraceParseOptions,
) !void {
    const as_of_ns = options.as_of_ns orelse nowRealtimeNs(io);
    const age_secs = @divTrunc(as_of_ns - source_mtime_ns, std.time.ns_per_s);
    for (trace.turns.items) |*turn| {
        if (turn.status != .ongoing) continue;
        const fresh = age_secs <= options.ongoing_threshold_secs;
        const reason = if (fresh) "fresh_ongoing_turn" else "stale_ongoing_file";
        if (fresh) trace.session.is_ongoing = true else turn.status = .aborted;
        try replaceOpt(allocator, &turn.status_reason, reason);
        try replaceOpt(allocator, &trace.session.status_reason, reason);
    }
    if (!trace.session.is_ongoing and trace.session.status_reason == null) {
        const reason = if (trace.turns.items.len == 0) "no_turns" else blk: {
            const last = trace.turns.items[trace.turns.items.len - 1];
            break :blk last.status_reason orelse @tagName(last.status);
        };
        try replaceOpt(allocator, &trace.session.status_reason, reason);
    }
    for (trace.tools.items) |*tool| {
        if (tool.lifecycle_status == .declared) tool.lifecycle_status = .unresolved;
        try finishToolOutputParts(allocator, tool);
    }
    trace.session.turn_count = @intCast(trace.turns.items.len);
}

pub fn parseSessionSummaryTrace(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: TraceParseOptions,
) !CanonicalSessionTrace {
    var sidecar_options = options;
    if (sidecar_options.sidecar_dir == null) sidecar_options.sidecar_dir = dir;
    const file = try antigravity_discovery.openTranscriptFile(io, dir, path);
    defer file.close(io);

    const stat = try file.stat(io);
    var reader = file.reader(io, &.{});
    var trace = parseSessionSource(
        io,
        allocator,
        path,
        &reader.interface,
        stat.mtime.nanoseconds,
        sidecar_options,
        true,
    ) catch |err| return SessionInput.preserveCancel(&reader, err);
    trace.parsed_file_stat = stat;
    return trace;
}

pub fn parseSessionSummaryTraceReader(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: *std.Io.Reader,
    source_mtime_ns: i128,
    options: TraceParseOptions,
) !CanonicalSessionTrace {
    const Ignore = struct {
        fn visit(_: void, _: []const u8, _: usize) !void {}
    };
    return parseSessionSummaryTraceReaderWithVisitor(
        io,
        allocator,
        path,
        reader,
        source_mtime_ns,
        options,
        {},
        Ignore.visit,
    );
}

pub fn parseSessionSummaryTraceReaderWithVisitor(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: *std.Io.Reader,
    source_mtime_ns: i128,
    options: TraceParseOptions,
    context: anytype,
    comptime visit: anytype,
) !CanonicalSessionTrace {
    var metrics = StreamMetrics{};
    return parseSessionSummaryTraceReaderWithVisitorMetrics(
        io,
        allocator,
        path,
        reader,
        source_mtime_ns,
        options,
        context,
        visit,
        &metrics,
    );
}

pub fn parseSessionSummaryTraceReaderWithVisitorMetrics(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: *std.Io.Reader,
    source_mtime_ns: i128,
    options: TraceParseOptions,
    context: anytype,
    comptime visit: anytype,
    metrics: *StreamMetrics,
) !CanonicalSessionTrace {
    var trace = CanonicalSessionTrace{ .session = try SessionRecord.init(allocator, path) };
    errdefer trace.deinit(allocator);
    trace.session.date_group = try deriveDateGroup(allocator, path);
    var parser = SummaryParser{
        .allocator = allocator,
        .trace = &trace,
    };
    defer parser.deinit();
    var pi_parser = PiParser.init(allocator, &trace, options, true);
    defer pi_parser.deinit();
    var claude = claude_parser.ClaudeParser.init(io, allocator, &trace, options, true);
    defer claude.deinit();
    var antigravity = antigravity_parser.AntigravityParser.init(allocator, &trace, options, true);
    defer antigravity.deinit();
    trace.source = try parseSessionLines(
        allocator,
        &trace,
        reader,
        context,
        visit,
        metrics,
        &parser,
        &pi_parser,
        &claude,
        &antigravity,
        options,
    );
    switch (trace.source) {
        .pi => try pi_parser.finish(io, source_mtime_ns),
        .claude => try claude.finish(io, source_mtime_ns),
        .antigravity => try antigravity.finish(
            io,
            source_mtime_ns,
            metrics.bytes_read,
            metrics.prefix_exhausted,
        ),
        .codex, .none => try parser.finish(io, source_mtime_ns, options),
    }
    try finalizeCanonicalArrays(allocator, &trace);
    try trace.verifyAdmission(options.admission);
    return trace;
}

const CodexEvent = enum {
    task_started,
    user_message,
    agent_message,
    task_complete,
    turn_aborted,
    @"error",
    token_count,
    thread_settings_applied,
    thread_name_updated,
};

const SummaryParser = struct {
    const Completion = enum {
        task_complete,
        task_complete_error,
        turn_aborted,
        @"error",
        synthetic_message_boundary,
    };

    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    turn_ids: std.StringHashMapUnmanaged(usize) = .empty,
    completions: std.ArrayList(?Completion) = .empty,
    current: ?usize = null,
    synthetic_turns: i64 = 0,
    saw_task_started: bool = false,

    fn deinit(self: *SummaryParser) void {
        var it = self.turn_ids.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.turn_ids.deinit(self.allocator);
        self.completions.deinit(self.allocator);
    }

    fn start(self: *SummaryParser, task: ?std.json.ObjectMap) !void {
        const index = self.completions.items.len;
        try self.completions.append(self.allocator, null);
        self.current = index;
        if (task == null) self.synthetic_turns += 1 else self.saw_task_started = true;
        const id = if (task) |payload| stringField(payload, "turn_id") else null;
        const ordinal = if (task == null) self.synthetic_turns else @as(i64, @intCast(index + 1));
        const key = if (id) |name|
            try self.allocator.dupe(u8, name)
        else
            try self.allocator.print("turn-{d}", .{ordinal});
        errdefer self.allocator.free(key);
        const entry = try self.turn_ids.getOrPut(self.allocator, key);
        if (entry.found_existing) self.allocator.free(key) else entry.value_ptr.* = index;
    }

    fn ensure(self: *SummaryParser, turn_id: ?[]const u8) !void {
        if (turn_id) |id| {
            if (self.turn_ids.get(id)) |index| self.current = index;
        }
        if (self.current == null) try self.start(null);
    }

    fn complete(self: *SummaryParser, reason: Completion) void {
        self.completions.items[self.current orelse return] = reason;
    }

    fn turnIndex(_: *const SummaryParser) ?usize {
        return null;
    }

    fn skipsLine(
        self: *SummaryParser,
        scratch: std.mem.Allocator,
        line: []const u8,
        facts: *const SessionFacts,
    ) !bool {
        const need_item = facts.workers.pending.count() > 0;
        const min_ordinal = facts.metadata.boundary.paginatedMinOrdinal();
        const decision = scanSummaryLine(
            scratch,
            line,
            need_item,
            min_ordinal,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const skipped = decision orelse return false;
        try applySessionTimestamp(self.allocator, &self.trace.session, skipped.timestamp);
        if (skipped.ensure_turn) try self.ensure(skipped.turn_id);
        return true;
    }

    fn apply(self: *SummaryParser, record: ParsedRecord) !void {
        if (record.isState()) return;
        try applySessionTimestamp(self.allocator, &self.trace.session, record.timestamp);
        const entry_type = record.root_type orelse {
            if (record.payload != null) return;
            return self.applyLegacy(record.root);
        };
        const kind = modeledCodexKind(record.root, entry_type) orelse return;
        const item = switch (kind) {
            .turn_context, .compacted => return self.ensure(null),
            .event_msg => return self.applyEvent(record.payload.?),
            .response_item => record.payload.?,
            .message,
            .function_call,
            .custom_tool_call,
            .function_call_output,
            .custom_tool_call_output,
            => record.root,
            else => return,
        };
        const item_type = stringField(item, "type") orelse return;
        const is_user = std.mem.eql(u8, item_type, "message") and
            std.mem.eql(u8, stringField(item, "role") orelse "", "user");
        if (is_user) {
            if (!try recordCodexUserMessage(self.allocator, &self.trace.session, item)) return;
            if (!self.saw_task_started) return self.start(null);
        }
        try self.ensure(stringField(item, "turn_id"));
    }

    fn applyLegacy(self: *SummaryParser, root: std.json.ObjectMap) !void {
        const kind = legacyKind(root) orelse return;
        if (kind == .user) {
            if (!try recordCodexUserMessage(self.allocator, &self.trace.session, root)) return;
            return self.start(null);
        }
        try self.ensure(null);
        if (kind == .assistant) self.complete(.synthetic_message_boundary);
    }

    fn applyEvent(self: *SummaryParser, payload: std.json.ObjectMap) !void {
        const event_type = stringField(payload, "type") orelse "";
        const id = stringField(payload, "turn_id");
        const kind = std.meta.stringToEnum(CodexEvent, event_type) orelse {
            if (isToolEvent(event_type)) try self.ensure(id);
            return;
        };
        const session = &self.trace.session;
        switch (kind) {
            .user_message => {
                const msg = codexUserEventText(payload) orelse return;
                try recordPromptExcerpt(self.allocator, session, msg);
                try self.ensure(id);
            },
            .agent_message => try self.ensure(id),
            .task_started => try self.start(payload),
            .@"error" => {
                try self.ensure(id);
                self.complete(.@"error");
            },
            .task_complete => self.complete(
                if (taskCompleteHasError(payload)) .task_complete_error else .task_complete,
            ),
            .turn_aborted => self.complete(.turn_aborted),
            .token_count => {
                try self.ensure(id);
                applyTokenCountToSession(session, payload);
            },
            .thread_settings_applied => try applyThreadSettings(self.allocator, session, payload),
            .thread_name_updated => {
                const name = stringField(payload, "thread_name") orelse
                    stringField(payload, "name");
                if (name) |value| try replaceOpt(self.allocator, &session.thread_name, value);
            },
        }
    }

    fn finish(
        self: *SummaryParser,
        io: std.Io,
        source_mtime_ns: i128,
        options: TraceParseOptions,
    ) !void {
        const session = &self.trace.session;
        session.turn_count = @intCast(self.completions.items.len);
        var reason: []const u8 = "no_turns";
        for (self.completions.items) |completion| {
            if (completion) |value| {
                reason = @tagName(value);
                continue;
            }
            const as_of_ns = options.as_of_ns orelse nowRealtimeNs(io);
            const age_secs = @divTrunc(as_of_ns - source_mtime_ns, std.time.ns_per_s);
            session.is_ongoing = age_secs <= options.ongoing_threshold_secs;
            reason = if (session.is_ongoing) "fresh_ongoing_turn" else "stale_ongoing_file";
            break;
        }
        try replaceOpt(self.allocator, &session.status_reason, reason);
    }
};

const OccurrenceSource = struct {
    source: std.json.ObjectMap,
    entry_type: []const u8,
    event_type: ?[]const u8,
    role: ?[]const u8,
    private: bool,

    fn init(
        root: std.json.ObjectMap,
        root_type: ?[]const u8,
        payload: ?std.json.ObjectMap,
    ) OccurrenceSource {
        const source = payload orelse root;
        const entry_type = occurrenceEntryType(root, root_type, source);
        const event_type = stringField(source, "type") orelse
            if (std.mem.eql(u8, entry_type, "message")) stringField(source, "role") else null;
        const role = stringField(source, "role") orelse role: {
            if (!std.mem.eql(u8, entry_type, "event_msg")) break :role null;
            const kind = event_type orelse "";
            if (std.mem.eql(u8, kind, "user_message")) break :role "user";
            if (std.mem.eql(u8, kind, "agent_message")) break :role "assistant";
            break :role null;
        };
        return .{
            .source = source,
            .entry_type = entry_type,
            .event_type = event_type,
            .role = role,
            .private = std.mem.eql(u8, entry_type, "reasoning") or
                std.mem.eql(u8, event_type orelse "", "reasoning"),
        };
    }

    fn textAlloc(self: OccurrenceSource, allocator: std.mem.Allocator) !?[]u8 {
        if (self.private) return null;
        const kind = self.event_type orelse "";
        if ((std.mem.eql(u8, self.entry_type, "response_item") and
            std.mem.eql(u8, kind, "message")) or std.mem.eql(u8, self.entry_type, "message"))
        {
            return try messageTextAlloc(allocator, self.source);
        }
        if (std.mem.eql(u8, self.entry_type, "event_msg") and
            oneOfString(kind, &.{ "user_message", "agent_message" }))
        {
            const message = stringField(self.source, "message") orelse
                stringField(self.source, "text") orelse "";
            return try allocator.dupe(u8, message);
        }
        return null;
    }
};

fn occurrenceEntryType(
    root: std.json.ObjectMap,
    root_type: ?[]const u8,
    source: std.json.ObjectMap,
) []const u8 {
    if (stringField(root, "record_type")) |kind| {
        return if (std.mem.eql(u8, kind, "state")) "state" else "unknown";
    }
    if (root_type) |kind| return kind;
    if (stringField(source, "type")) |kind| {
        const allowed = &.{
            "session_meta",       "turn_context",  "compacted",
            "event_msg",          "response_item", "world_state",
            "token_usage_record",
        };
        return if (oneOfString(kind, allowed)) kind else "unknown";
    }
    if (root.get("id") != null and root.get("timestamp") != null) return "session_meta";
    if (root.get("role") != null) return "message";
    if (root.get("call_id") != null and root.get("arguments") != null) return "function_call";
    if (root.get("call_id") != null and root.get("output") != null) return "function_call_output";
    if (root.get("encrypted_content") != null) return "reasoning";
    return "unknown";
}

fn appendOccurrence(parser: *TraceParser, record: ParsedRecord) !usize {
    const allocator = parser.allocator;
    const trace = parser.trace;
    const source = OccurrenceSource.init(record.root, record.root_type, record.payload);
    var text = try source.textAlloc(allocator);
    defer freeOpt(allocator, text);
    const visible = try occurrenceMessageVisible(parser, source, &text, record.timestamp);
    var occurrence = try TraceOccurrence.init(
        allocator,
        trace.session.path,
        record.line_number,
        trace.occurrences.items.len + trace.occurrences_omitted,
        if (parser.current_turn_index) |index| trace.turns.items[index].turn_index else null,
        source.entry_type,
        source.event_type,
        source.role,
        text,
        source.private,
    );
    errdefer occurrence.deinit(allocator);
    occurrence.message_visible = visible;
    occurrence.timestamp = if (record.timestamp) |value|
        try normalizeTimestampAlloc(allocator, value)
    else
        null;
    occurrence.payload_json = if (!source.private and parser.options.include_occurrence_payloads)
        try stringifyJsonValue(
            allocator,
            if (record.payload != null)
                record.root.get("payload").?
            else
                std.json.Value{ .object = record.root },
        )
    else
        null;
    occurrence.raw_json = if (parser.options.include_raw)
        try allocator.dupe(u8, record.line)
    else
        null;
    occurrence.format = traceFormat(record.root, record.root_type, record.payload);
    try trace.occurrences.append(allocator, occurrence);
    return trace.occurrences.items.len - 1;
}

fn occurrenceMessageVisible(
    parser: *TraceParser,
    source: OccurrenceSource,
    text: *?[]u8,
    timestamp: ?[]const u8,
) !bool {
    const allocator = parser.allocator;
    const role = source.role orelse return false;
    const message = text.* orelse return false;
    if (!oneOfString(role, &.{ "user", "assistant" })) return false;
    const selected = if (std.mem.eql(u8, role, "assistant")) stripEchoView(message) else message;
    const normalized = try normalizeMessageTextAlloc(allocator, selected);
    allocator.free(message);
    text.* = normalized;
    if (normalized.len == 0) return false;
    if (std.mem.eql(u8, role, "user") and isMetaUserMessage(normalized)) return false;
    const carrier: u8 = if (std.mem.eql(u8, source.entry_type, "event_msg")) 0b10 else 0b01;
    const counterpart: u8 = if (carrier == 0b01) 0b10 else 0b01;
    const digest = messageMirrorDigest(
        role,
        normalized,
        try messageTurnKey(parser, source.source, source.entry_type, role),
        timestamp,
    );
    const entry = try parser.seen_messages.getOrPut(digest);
    if (!entry.found_existing) entry.value_ptr.* = 0;
    const visible = entry.value_ptr.* & counterpart == 0;
    entry.value_ptr.* |= carrier;
    return visible;
}

fn computeSourceEventId(path: []const u8, line_number: usize, ordinal: usize) [71]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("trace-source-event/v1\x00");
    hasher.update(path);
    var number: [8]u8 = undefined;
    std.mem.writeInt(u64, &number, @intCast(line_number), .big);
    hasher.update(&number);
    std.mem.writeInt(u64, &number, @intCast(ordinal), .big);
    hasher.update(&number);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    var identity: [71]u8 = undefined;
    @memcpy(identity[0..7], "sha256:");
    @memcpy(identity[7..], &hex);
    return identity;
}

fn traceFormat(
    root: std.json.ObjectMap,
    root_type: ?[]const u8,
    payload: ?std.json.ObjectMap,
) TraceFormat {
    if (root_type != null) return .new_044_plus;
    if (payload != null) return .mid_payload_meta;
    if ((root.get("id") != null and root.get("timestamp") != null) or
        (root.get("role") != null and root.get("content") != null) or
        (root.get("call_id") != null and root.get("arguments") != null) or
        (root.get("call_id") != null and root.get("output") != null) or
        root.get("encrypted_content") != null)
    {
        return .old_2025_08_root_meta;
    }
    return .unknown;
}

fn oneOfString(value: []const u8, allowed: []const []const u8) bool {
    for (allowed) |candidate| if (std.mem.eql(u8, value, candidate)) return true;
    return false;
}

const SkippedLine = struct {
    timestamp: ?[]const u8,
    ensure_turn: bool,
    turn_id: ?[]const u8,
};

fn scanSummaryLine(
    allocator: std.mem.Allocator,
    line: []const u8,
    need_item: bool,
    min_ordinal: ?u64,
) !?SkippedLine {
    const filter: fast_json.SummaryScanFilter = if (need_item)
        .codex_summary_need_item
    else
        .codex_summary;
    const scanned = try fast_json.scanSummaryObjectLeaky(allocator, line, filter) orelse
        return null;
    if (min_ordinal) |min| {
        if ((scanned.ordinal orelse return null) < min) return null;
    }
    const entry_type = scanned.root_type orelse return null;
    const response = std.mem.eql(u8, entry_type, "response_item");
    if (!response and !std.mem.eql(u8, entry_type, "event_msg")) return null;
    if (response and need_item) return null;
    const payload = scanned.payload;
    const kind = payload.kind orelse return null;
    const agent = std.mem.eql(u8, kind, "agent_message");
    if (response) {
        if (std.mem.eql(u8, kind, "message") and
            std.mem.eql(u8, payload.role orelse "", "user")) return null;
        if (oneOfString(kind, &spawn_declaration_kinds) and
            kindFromName(payload.name orelse "") == .spawn_agent) return null;
    } else if (!agent and (std.meta.stringToEnum(CodexEvent, kind) != null or
        std.meta.stringToEnum(WorkerEvent, kind) != null)) return null;
    return .{
        .timestamp = scanned.timestamp orelse payload.timestamp,
        .ensure_turn = response or agent or isToolEvent(kind),
        .turn_id = payload.turn_id,
    };
}

fn applySessionContextFields(
    allocator: std.mem.Allocator,
    session: *SessionRecord,
    ctx: std.json.ObjectMap,
) !void {
    if (session.model == null) {
        if (stringField(ctx, "model")) |v| try replaceOpt(allocator, &session.model, v);
    }
    if (session.cwd == null) {
        if (stringField(ctx, "cwd")) |v| try replaceOpt(allocator, &session.cwd, v);
    }
}

fn applyTokenCountToSession(session: *SessionRecord, payload: std.json.ObjectMap) void {
    const info = objectField(payload, "info") orelse payload;
    noteTokenUsageObservation(session, info);
    const total = objectField(info, "total_token_usage") orelse
        objectField(info, "last_token_usage") orelse return;
    if (intField(total, "input_tokens")) |v| session.input_tokens = v;
    if (intField(total, "cached_input_tokens")) |v| session.cached_input_tokens = v;
    if (intField(total, "output_tokens")) |v| session.output_tokens = v;
    if (intField(total, "reasoning_output_tokens")) |v| session.reasoning_output_tokens = v;
    if (intField(total, "total_tokens")) |v| session.total_tokens = v;
}

fn noteTokenUsageObservation(session: *SessionRecord, info: std.json.ObjectMap) void {
    if (objectField(info, "total_token_usage") != null or
        objectField(info, "last_token_usage") != null)
    {
        session.token_usage_observation_count += 1;
    }
}

fn valueObject(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |obj| obj,
        else => null,
    };
}

fn valueArray(value: std.json.Value) ?std.json.Array {
    return switch (value) {
        .array => |arr| arr,
        else => null,
    };
}

fn intField(root: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = root.get(key) orelse return null;
    return switch (value) {
        .integer => |v| v,
        .float => |v| blk: {
            // The upper i64 bound rounds to 2^63 in f64 and must stay exclusive.
            if (!std.math.isFinite(v) or v < -0x1p63 or v >= 0x1p63) break :blk null;
            break :blk @intFromFloat(v);
        },
        else => null,
    };
}

fn nestedObject(root: std.json.ObjectMap, a: []const u8, b: []const u8) ?std.json.ObjectMap {
    const first = objectField(root, a) orelse return null;
    return objectField(first, b);
}

fn dupReplace(allocator: std.mem.Allocator, old: ?[]u8, value: []const u8) ![]u8 {
    const replacement = try allocator.dupe(u8, value);
    if (old) |v| allocator.free(v);
    return replacement;
}

fn deriveDateGroup(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    var i: usize = 0;
    while (i + 10 <= path.len) : (i += 1) {
        if (i > 0 and path[i - 1] != '/') continue;
        if (i + 10 < path.len and path[i + 10] != '/') continue;
        if (std.ascii.isDigit(path[i]) and std.ascii.isDigit(path[i + 1]) and
            std.ascii.isDigit(path[i + 2]) and std.ascii.isDigit(path[i + 3]) and
            path[i + 4] == '/' and std.ascii.isDigit(path[i + 5]) and
            std.ascii.isDigit(path[i + 6]) and path[i + 7] == '/' and
            std.ascii.isDigit(path[i + 8]) and std.ascii.isDigit(path[i + 9]))
        {
            return try allocator.print("{s}-{s}-{s}", .{
                path[i .. i + 4],
                path[i + 5 .. i + 7],
                path[i + 8 .. i + 10],
            });
        }
    }
    return null;
}

fn applySessionMeta(
    allocator: std.mem.Allocator,
    session: *SessionRecord,
    meta: std.json.ObjectMap,
    record_ordinal: ?u64,
) !HistoryBoundary {
    if (stringField(meta, "id")) |v| try replaceOpt(allocator, &session.session_id, v);
    if (stringField(meta, "session_id")) |v| try replaceOpt(allocator, &session.root_session_id, v);
    if (stringField(meta, "cwd")) |v| try replaceOpt(allocator, &session.cwd, v);
    if (stringField(meta, "originator")) |v| try replaceOpt(allocator, &session.originator, v);
    if (stringField(meta, "cli_version")) |v| try replaceOpt(allocator, &session.cli_version, v);
    if (stringField(meta, "model")) |v| try replaceOpt(allocator, &session.model, v);
    if (stringField(meta, "model_provider")) |v| {
        try replaceOpt(allocator, &session.model_provider, v);
    }
    if (stringField(meta, "thread_name")) |v| try replaceOpt(allocator, &session.thread_name, v);
    if (stringField(meta, "git_branch")) |v| try replaceOpt(allocator, &session.git_branch, v);
    if (stringField(meta, "git_commit_hash")) |v| {
        try replaceOpt(allocator, &session.git_commit_hash, v);
    }
    if (stringField(meta, "git_repository_url")) |v| {
        try replaceOpt(allocator, &session.git_repository_url, v);
    }
    const nested_parent = if (workerSource(meta)) |source|
        stringField(source, "parent_thread_id")
    else
        null;
    const parent_thread_id = stringField(meta, "parent_thread_id") orelse nested_parent;
    const forked_from_id = stringField(meta, "forked_from_id");
    if (stringField(meta, "parent_thread_id") != null and nested_parent != null and
        !std.mem.eql(u8, parent_thread_id.?, nested_parent.?))
    {
        session.lineage_conflict = true;
    }
    session.control_parent_session_id = try dupOpt(allocator, parent_thread_id);
    session.forked_from_session_id = try dupOpt(allocator, forked_from_id);
    const boundary = resolveHistoryBoundary(meta, forked_from_id, record_ordinal);
    session.subagent_history_start_ordinal = boundary.start_ordinal;
    if (forked_from_id orelse parent_thread_id) |v| {
        try replaceOpt(allocator, &session.parent_session_id, v);
        try replaceOpt(
            allocator,
            &session.parent_relation,
            if (forked_from_id != null) "forked_from_id" else "parent_thread_id",
        );
    }
    if (session.root_session_id == null) {
        if (session.session_id) |v| try replaceOpt(allocator, &session.root_session_id, v);
    }
    if (nestedObject(meta, "source", "subagent")) |_| session.is_external_worker = true;
    if (parent_thread_id != null) session.is_external_worker = true;
    if (objectField(meta, "git")) |git| {
        if (stringField(git, "branch")) |v| try replaceOpt(allocator, &session.git_branch, v);
        if (stringField(git, "commit_hash")) |v| {
            try replaceOpt(allocator, &session.git_commit_hash, v);
        }
        if (stringField(git, "repository_url")) |v| {
            try replaceOpt(allocator, &session.git_repository_url, v);
        }
    }
    return boundary;
}

const HistoryBoundaryKind = enum {
    none,
    copied_prefix,
    paginated_no_copy,
};

const HistoryBoundary = struct {
    kind: HistoryBoundaryKind = .none,
    start_ordinal: ?u64 = null,

    fn paginatedMinOrdinal(self: HistoryBoundary) ?u64 {
        return if (self.kind == .paginated_no_copy) self.start_ordinal else null;
    }
};

const ExplicitHistoryStart = union(enum) {
    absent,
    valid: u64,
    invalid,
};

fn explicitHistoryStart(meta: std.json.ObjectMap) ExplicitHistoryStart {
    const raw = meta.get("subagent_history_start_ordinal") orelse return .absent;
    if (raw == .null) return .absent;
    return if (raw == .integer and raw.integer >= 0)
        .{ .valid = @intCast(raw.integer) }
    else
        .invalid;
}

fn paginatedNoCopyBoundary(
    meta: std.json.ObjectMap,
    forked_from_id: ?[]const u8,
    record_ordinal: ?u64,
) HistoryBoundary {
    const forked = forked_from_id orelse return .{};
    if (forked.len == 0) return .{};
    if (!std.mem.eql(u8, stringField(meta, "history_mode") orelse "", "paginated")) return .{};
    const base = objectField(meta, "history_base") orelse return .{};
    const base_thread = stringField(base, "thread_id") orelse return .{};
    if (!std.mem.eql(u8, base_thread, forked)) return .{};
    const base_end = ordinalField(base, "end_ordinal_exclusive") orelse return .{};
    const forked_end = ordinalField(meta, "forked_from_ordinal_exclusive") orelse return .{};
    if (base_end != forked_end) return .{};
    if (base.get("end_byte_offset") != null and ordinalField(base, "end_byte_offset") == null) {
        return .{};
    }
    const line_ordinal = record_ordinal orelse return .{};
    if (line_ordinal < base_end) return .{};
    return .{ .kind = .paginated_no_copy, .start_ordinal = base_end };
}

fn resolveHistoryBoundary(
    meta: std.json.ObjectMap,
    forked_from_id: ?[]const u8,
    record_ordinal: ?u64,
) HistoryBoundary {
    return switch (explicitHistoryStart(meta)) {
        .valid => |start| .{ .kind = .copied_prefix, .start_ordinal = start },
        .invalid => .{},
        .absent => paginatedNoCopyBoundary(meta, forked_from_id, record_ordinal),
    };
}

fn validatePaginatedRecordOrdinal(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    boundary: HistoryBoundary,
    record: ParsedRecord,
) !bool {
    const min = boundary.paginatedMinOrdinal() orelse return true;
    if (primaryLine(record.line_number)) return true;
    const pos = record.ordinal() orelse {
        const warning = try allocator.print(
            "{s}:{d}: missing or invalid rollout ordinal; " ++
                "paginated history boundary requires record ordinals",
            .{ trace.session.path, record.line_number },
        );
        errdefer allocator.free(warning);
        try trace.warnings.append(allocator, warning);
        return false;
    };
    if (pos < min) {
        const warning = try allocator.print(
            "{s}:{d}: rollout ordinal {d} precedes paginated history boundary {d}",
            .{ trace.session.path, record.line_number, pos, min },
        );
        errdefer allocator.free(warning);
        try trace.warnings.append(allocator, warning);
        return false;
    }
    return true;
}

fn primaryLine(line_number: usize) bool {
    return line_number == 1;
}

const PrimaryMetadata = struct {
    inherited_session_id: ?[]u8 = null,
    boundary: HistoryBoundary = .{},

    fn deinit(self: *PrimaryMetadata, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.inherited_session_id);
    }
};

fn workerSource(meta: std.json.ObjectMap) ?std.json.ObjectMap {
    const subagent = nestedObject(meta, "source", "subagent") orelse return null;
    return objectField(subagent, "thread_spawn");
}

fn ordinalField(object: std.json.ObjectMap, field: []const u8) ?u64 {
    const value = object.get(field) orelse return null;
    return if (value == .integer and value.integer >= 0) @intCast(value.integer) else null;
}

fn applyPrimarySessionMeta(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    meta: std.json.ObjectMap,
    state: *PrimaryMetadata,
    record: ParsedRecord,
) !void {
    if (primaryLine(record.line_number)) {
        state.boundary = try applySessionMeta(allocator, &trace.session, meta, record.ordinal());
        if (state.boundary.kind != .paginated_no_copy) {
            state.inherited_session_id = try dupOpt(
                allocator,
                trace.session.forked_from_session_id,
            );
        }
        try appendMetadataWorkerEdge(allocator, trace, meta);
        return;
    }
    const later_id = stringField(meta, "id") orelse return;
    const primary_id = trace.session.session_id orelse {
        const warning = try allocator.print(
            "{s}:{d}: session_meta {s} after the first line establishes no session identity",
            .{ trace.session.path, record.line_number, later_id },
        );
        errdefer allocator.free(warning);
        try trace.warnings.append(allocator, warning);
        return;
    };
    if (state.inherited_session_id) |expected| {
        const within_prefix = trace.session.subagent_history_start_ordinal == null or
            record.isInherited(trace.session);
        if (within_prefix and std.mem.eql(u8, later_id, expected)) {
            try replaceNullable(
                allocator,
                &state.inherited_session_id,
                stringField(meta, "forked_from_id"),
            );
            return;
        }
    }
    if (!std.mem.eql(u8, later_id, primary_id)) {
        const warning = try allocator.print(
            "{s}:{d}: conflicting later session_meta {s} preserved as an occurrence; " ++
                "primary session {s} remains authoritative",
            .{ trace.session.path, record.line_number, later_id, primary_id },
        );
        errdefer allocator.free(warning);
        try trace.warnings.append(allocator, warning);
    }
}

fn applyTurnContext(
    allocator: std.mem.Allocator,
    turn: *TurnRecord,
    ctx: std.json.ObjectMap,
) !void {
    if (stringField(ctx, "model")) |v| try replaceOpt(allocator, &turn.model, v);
    if (stringField(ctx, "cwd")) |v| try replaceOpt(allocator, &turn.cwd, v);
    if (stringField(ctx, "reasoning_effort") orelse stringField(ctx, "effort")) |v| {
        try replaceOpt(allocator, &turn.reasoning_effort, v);
    }
}

fn startTurn(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    path: []const u8,
    current_turn_index: *?usize,
    turn_id_opt: ?[]const u8,
    timestamp: ?[]const u8,
) !usize {
    var owned_id: ?[]u8 = null;
    defer if (owned_id) |v| allocator.free(v);
    const turn_id = turn_id_opt orelse blk: {
        owned_id = try allocator.print("turn-{d}", .{trace.turns.items.len + 1});
        break :blk owned_id.?;
    };
    var turn = TurnRecord{
        .path = try allocator.dupe(u8, path),
        .turn_id = &.{},
        .turn_index = @intCast(trace.turns.items.len + 1),
        .status = .ongoing,
    };
    errdefer turn.deinit(allocator);
    turn.turn_id = try allocator.dupe(u8, turn_id);
    turn.session_id = try dupOpt(allocator, trace.session.session_id);
    turn.started_at = try dupOpt(allocator, timestamp);
    if (trace.session.thread_name) |name| turn.thread_name = try allocator.dupe(u8, name);
    try trace.turns.append(allocator, turn);
    current_turn_index.* = trace.turns.items.len - 1;
    return current_turn_index.*.?;
}

fn startSyntheticTurn(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    path: []const u8,
    current_turn_index: *?usize,
    synthetic_turns: *i64,
    timestamp: ?[]const u8,
) !usize {
    synthetic_turns.* += 1;
    const turn_id = try allocator.print("turn-{d}", .{synthetic_turns.*});
    defer allocator.free(turn_id);
    return startTurn(allocator, trace, path, current_turn_index, turn_id, timestamp);
}

fn attachUserMessage(allocator: std.mem.Allocator, turn: *TurnRecord, text: []const u8) !void {
    if (turn.user_message == null) try replaceUserMessage(allocator, turn, text);
}

fn replaceUserMessage(allocator: std.mem.Allocator, turn: *TurnRecord, text: []const u8) !void {
    const message = try allocator.dupe(u8, text);
    errdefer allocator.free(message);
    const preview = try previewAlloc(allocator, text);
    if (turn.user_message) |old| allocator.free(old);
    if (turn.user_preview) |old| allocator.free(old);
    turn.user_message = message;
    turn.user_preview = preview;
}

fn attachAssistantMessage(
    allocator: std.mem.Allocator,
    turn: *TurnRecord,
    text: []const u8,
    line_number: usize,
) !void {
    const message = try allocator.dupe(u8, text);
    errdefer allocator.free(message);
    const preview = try previewAlloc(allocator, text);
    if (turn.final_answer) |old| allocator.free(old);
    turn.final_answer = message;
    turn.final_answer_line = line_number;
    if (turn.assistant_preview) |old| allocator.free(old);
    turn.assistant_preview = preview;
}

fn completeTurn(
    allocator: std.mem.Allocator,
    turn: *TurnRecord,
    status: TurnStatus,
    reason: []const u8,
    timestamp: ?[]const u8,
    payload: std.json.ObjectMap,
) !void {
    turn.status = status;
    turn.status_reason = try dupReplace(allocator, turn.status_reason, reason);
    if (timestamp) |ts| try replaceOpt(allocator, &turn.completed_at, ts);
    if (intField(payload, "duration_ms")) |v| turn.duration_ms = v;
    if (intField(payload, "duration")) |v| turn.duration_ms = v;
    if (intField(payload, "duration_secs")) |v| {
        if (durationMilliseconds(v)) |milliseconds| turn.duration_ms = milliseconds;
    }
}

fn durationMilliseconds(seconds: i64) ?i64 {
    return std.math.mul(i64, seconds, 1000) catch null;
}

fn taskCompleteHasError(payload: std.json.ObjectMap) bool {
    const value = payload.get("error") orelse return false;
    return switch (value) {
        .null => false,
        .bool => |b| b,
        .string => |s| s.len > 0,
        else => true,
    };
}

fn codexErrorInfoName(error_obj: std.json.ObjectMap) ?[]const u8 {
    const info = error_obj.get("codex_error_info") orelse return null;
    return switch (info) {
        .string => |text| if (text.len > 0) text else null,
        .object => |obj| if (obj.count() == 1 and obj.keys()[0].len > 0)
            obj.keys()[0]
        else
            null,
        else => null,
    };
}

fn codexErrorTextAlloc(
    allocator: std.mem.Allocator,
    payload: std.json.ObjectMap,
) ![]u8 {
    if (nonEmptyStringField(payload, "message")) |message| {
        return allocator.dupe(u8, message);
    }
    if (objectField(payload, "error")) |err_obj| {
        const info = codexErrorInfoName(err_obj);
        const message = nonEmptyStringField(err_obj, "message");
        if (info != null and message != null) {
            return allocator.print("{s}: {s}", .{ info.?, message.? });
        }
        if (message) |text| return allocator.dupe(u8, text);
        if (info) |code| return allocator.dupe(u8, code);
        return allocator.dupe(u8, "error");
    }
    if (nonEmptyStringField(payload, "error")) |text| return allocator.dupe(u8, text);
    return allocator.dupe(u8, "error");
}

test "numeric fields ignore unrepresentable integer values" {
    const allocator = std.testing.allocator;
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(allocator);
    const cases = [_]struct { value: f64, expected: ?i64 }{
        .{ .value = 3.9, .expected = 3 },
        .{ .value = -3.9, .expected = -3 },
        .{ .value = -0x1p63, .expected = std.math.minInt(i64) },
        .{ .value = 0x1p63, .expected = null },
        .{ .value = -0x1p64, .expected = null },
        .{ .value = std.math.inf(f64), .expected = null },
        .{ .value = -std.math.inf(f64), .expected = null },
        .{ .value = std.math.nan(f64), .expected = null },
    };
    for (cases) |case| {
        try object.put(allocator, "value", .{ .float = case.value });
        try std.testing.expectEqual(case.expected, intField(object, "value"));
    }
    try std.testing.expectEqual(@as(?i64, 3000), durationMilliseconds(3));
    try std.testing.expectEqual(@as(?i64, -3000), durationMilliseconds(-3));
    try std.testing.expectEqual(@as(?i64, null), durationMilliseconds(std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(?i64, null), durationMilliseconds(std.math.minInt(i64)));
}

test "message replacements preserve allocation ownership at every failure" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        checkMessageReplacementAllocationFailures,
        .{},
    );
}

fn checkMessageReplacementAllocationFailures(allocator: std.mem.Allocator) !void {
    var turn = TurnRecord{
        .path = try allocator.dupe(u8, "trace.jsonl"),
        .turn_id = &.{},
        .turn_index = 1,
    };
    defer turn.deinit(allocator);
    try replaceUserMessage(allocator, &turn, "user one");
    try replaceUserMessage(allocator, &turn, "user two");
    try attachAssistantMessage(allocator, &turn, "assistant one", 1);
    try attachAssistantMessage(allocator, &turn, "assistant two", 2);
    try replaceOpt(allocator, &turn.model, "initial");
    try replaceOpt(allocator, &turn.model, turn.model.?);
    try std.testing.expectEqualStrings("initial", turn.model.?);
}

fn applyTokenCount(turn: *TurnRecord, session: *SessionRecord, payload: std.json.ObjectMap) void {
    const info = objectField(payload, "info") orelse payload;
    noteTokenUsageObservation(session, info);
    if (objectField(info, "total_token_usage")) |total| {
        applyCumulativeToken(
            &turn.input_tokens,
            &session.input_tokens,
            intField(total, "input_tokens"),
        );
        applyCumulativeToken(
            &turn.cached_input_tokens,
            &session.cached_input_tokens,
            intField(total, "cached_input_tokens"),
        );
        applyCumulativeToken(
            &turn.output_tokens,
            &session.output_tokens,
            intField(total, "output_tokens"),
        );
        applyCumulativeToken(
            &turn.reasoning_output_tokens,
            &session.reasoning_output_tokens,
            intField(total, "reasoning_output_tokens"),
        );
        applyCumulativeToken(
            &turn.total_tokens,
            &session.total_tokens,
            intField(total, "total_tokens"),
        );
        return;
    }
    const last = objectField(info, "last_token_usage") orelse return;
    applyTurnToken(
        &turn.input_tokens,
        &session.input_tokens,
        intField(last, "input_tokens"),
    );
    applyTurnToken(
        &turn.cached_input_tokens,
        &session.cached_input_tokens,
        intField(last, "cached_input_tokens"),
    );
    applyTurnToken(
        &turn.output_tokens,
        &session.output_tokens,
        intField(last, "output_tokens"),
    );
    applyTurnToken(
        &turn.reasoning_output_tokens,
        &session.reasoning_output_tokens,
        intField(last, "reasoning_output_tokens"),
    );
    applyTurnToken(
        &turn.total_tokens,
        &session.total_tokens,
        intField(last, "total_tokens"),
    );
}

fn applyCumulativeToken(
    turn: *?i64,
    session: *?i64,
    next: ?i64,
) void {
    const value = next orelse return;
    const prior_session = session.* orelse 0;
    const prior_turn = turn.* orelse 0;
    const baseline = if (prior_session >= prior_turn)
        prior_session - prior_turn
    else
        0;
    turn.* = if (value >= baseline) value - baseline else value;
    session.* = value;
}

fn applyTurnToken(
    turn: *?i64,
    session: *?i64,
    next: ?i64,
) void {
    const value = next orelse return;
    const prior_session = session.* orelse 0;
    const prior_turn = turn.* orelse 0;
    const baseline = if (prior_session >= prior_turn)
        prior_session - prior_turn
    else
        0;
    turn.* = value;
    session.* = std.math.add(i64, baseline, value) catch value;
}

fn tokenEvent(
    allocator: std.mem.Allocator,
    occurrence_index: usize,
    turn_index: i64,
    session: SessionRecord,
    payload: std.json.ObjectMap,
) !TokenEventRecord {
    const info = objectField(payload, "info") orelse payload;
    const total_usage = objectField(info, "total_token_usage");
    const last_usage = objectField(info, "last_token_usage");
    const total = tokenUsage(payload);
    const model = try dupOpt(allocator, session.model);
    errdefer freeOpt(allocator, model);
    const service_tier = try dupOpt(allocator, session.service_tier);
    return .{
        .occurrence_index = occurrence_index,
        .turn_index = turn_index,
        .input_tokens = if (total) |value|
            intField(value, "input_tokens")
        else
            null,
        .cached_input_tokens = if (total) |value|
            intField(value, "cached_input_tokens")
        else
            null,
        .output_tokens = if (total) |value|
            intField(value, "output_tokens")
        else
            null,
        .reasoning_output_tokens = if (total) |value|
            intField(value, "reasoning_output_tokens")
        else
            null,
        .total_tokens = if (total) |value|
            intField(value, "total_tokens")
        else
            null,
        .total_input_tokens = tokenField(total_usage, "input_tokens"),
        .total_cached_input_tokens = tokenField(total_usage, "cached_input_tokens"),
        .total_output_tokens = tokenField(total_usage, "output_tokens"),
        .total_reasoning_output_tokens = tokenField(total_usage, "reasoning_output_tokens"),
        .total_total_tokens = tokenField(total_usage, "total_tokens"),
        .last_input_tokens = tokenField(last_usage, "input_tokens"),
        .last_cached_input_tokens = tokenField(last_usage, "cached_input_tokens"),
        .last_output_tokens = tokenField(last_usage, "output_tokens"),
        .last_reasoning_output_tokens = tokenField(last_usage, "reasoning_output_tokens"),
        .last_total_tokens = tokenField(last_usage, "total_tokens"),
        .has_total_usage = total_usage != null,
        .has_last_usage = last_usage != null,
        .model = model,
        .service_tier = service_tier,
    };
}

fn tokenField(usage: ?std.json.ObjectMap, field: []const u8) ?i64 {
    return if (usage) |value| intField(value, field) else null;
}

fn tokenUsage(payload: std.json.ObjectMap) ?std.json.ObjectMap {
    const info = objectField(payload, "info") orelse payload;
    return objectField(info, "total_token_usage") orelse
        objectField(info, "last_token_usage");
}

/// Builds the per-request row for one Codex token_usage_record, under the same
/// contract as Claude Code request rows. The request is keyed by the authoring
/// thread and its response. `thread_id` names the authoring rollout; the
/// record's `session_id` names the root conversation and is not authorship.
fn usageRecordEvent(
    allocator: std.mem.Allocator,
    occurrence_index: usize,
    turn_index: ?i64,
    session: SessionRecord,
    payload: std.json.ObjectMap,
) !TokenEventRecord {
    const thread_id = nonEmptyStringField(payload, "thread_id");
    const response_id = nonEmptyStringField(payload, "response_id");
    const usage = ResponseUsage.read(payload);
    var event = TokenEventRecord{
        .occurrence_index = occurrence_index,
        .turn_index = turn_index,
        .has_last_usage = usage.present,
        .usage_model = "per-request",
        .request_record = requestAuthorship(session.session_id, thread_id),
        .usage_finality = "final",
        .quantity_state = @tagName(usage.state),
    };
    errdefer event.deinit(allocator);
    if (thread_id != null and response_id != null) {
        event.request_key = try std.fmt.allocPrint(
            allocator,
            "{s}:{s}",
            .{ thread_id.?, response_id.? },
        );
    }
    event.model = try dupOpt(allocator, session.model);
    event.service_tier = try dupOpt(allocator, session.service_tier);
    if (usage.state == .usable) usage.fill(&event);
    return event;
}

/// A record names its authoring thread. It was written here when that thread
/// is this rollout's primary session; a copied record names another thread.
fn requestAuthorship(session_id: ?[]const u8, thread_id: ?[]const u8) ?[]const u8 {
    const thread = thread_id orelse return null;
    const primary = session_id orelse return "unplaced";
    return if (std.mem.eql(u8, thread, primary)) "here" else "elsewhere";
}

fn nonEmptyStringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const text = stringField(object, key) orelse return null;
    return if (text.len == 0) null else text;
}

/// Final usage of one Codex model response. Input includes its cached and
/// cache-write subsets, and total is input plus output.
const ResponseUsage = struct {
    present: bool = false,
    state: usage_counters.QuantityState = .missing,
    input: ?i64 = null,
    cached: ?i64 = null,
    cache_write: ?i64 = null,
    output: ?i64 = null,
    reasoning: ?i64 = null,
    total: ?i64 = null,

    fn read(payload: std.json.ObjectMap) ResponseUsage {
        const object = objectField(payload, "usage") orelse return .{};
        var usage = ResponseUsage{ .present = true, .state = .usable };
        usage.input = usage.counter(object, "input_tokens", .missing);
        usage.output = usage.counter(object, "output_tokens", .missing);
        usage.total = usage.counter(object, "total_tokens", .missing);
        usage.cached = usage.counter(object, "cached_input_tokens", .usable);
        usage.cache_write = usage.counter(object, "cache_write_input_tokens", .usable);
        usage.reasoning = usage.counter(object, "reasoning_output_tokens", .usable);
        if (usage.state == .usable and !usage.consistent()) usage.state = .invalid;
        return usage;
    }

    /// `absent` is the state an absent counter implies: core counters are
    /// required, while detail counters may be omitted.
    fn counter(
        self: *ResponseUsage,
        object: std.json.ObjectMap,
        key: []const u8,
        absent: usage_counters.QuantityState,
    ) ?i64 {
        switch (usage_counters.counter(object, key)) {
            .absent => self.state = self.state.combine(absent),
            .invalid => self.state = self.state.combine(.invalid),
            .value => |value| return value,
        }
        return null;
    }

    fn consistent(self: ResponseUsage) bool {
        const input = self.input.?;
        const output = self.output.?;
        const sum = std.math.add(i64, input, output) catch return false;
        const cached = std.math.add(i64, self.cached orelse 0, self.cache_write orelse 0) catch
            return false;
        return sum == self.total.? and cached <= input and (self.reasoning orelse 0) <= output;
    }

    fn fill(self: ResponseUsage, event: *TokenEventRecord) void {
        std.debug.assert(self.state == .usable);
        event.input_tokens = self.input;
        event.cached_input_tokens = self.cached;
        event.output_tokens = self.output;
        event.reasoning_output_tokens = self.reasoning;
        event.total_tokens = self.total;
        event.last_input_tokens = self.input;
        event.last_cached_input_tokens = self.cached;
        event.last_output_tokens = self.output;
        event.last_reasoning_output_tokens = self.reasoning;
        event.last_total_tokens = self.total;
        event.cache_creation_input_tokens = self.cache_write;
    }
};

/// Input, cached input, output, reasoning output and total counters.
const UsageTuple = [5]?i64;

/// The usage a snapshot reports; two snapshots with equal keys report the same
/// usage, so the later one is a re-report of the first.
const SnapshotKey = struct {
    has_total: bool,
    has_last: bool,
    total: UsageTuple,
    last: UsageTuple,

    fn of(event: TokenEventRecord) SnapshotKey {
        return .{
            .has_total = event.has_total_usage,
            .has_last = event.has_last_usage,
            .total = .{
                event.total_input_tokens,  event.total_cached_input_tokens,
                event.total_output_tokens, event.total_reasoning_output_tokens,
                event.total_total_tokens,
            },
            .last = lastUsageTuple(event),
        };
    }

    /// No total and no last usage: the snapshot asserts no counter at all.
    fn usageLess(self: SnapshotKey) bool {
        if (!self.has_total and !self.has_last) return true;
        for (self.total, self.last) |total, last| {
            if (total != null or last != null) return false;
        }
        return true;
    }
};

const RecordCoverage = std.AutoHashMapUnmanaged(UsageTuple, usize);
/// Whether the first snapshot with a key was dropped.
const SnapshotDecisions = std.AutoHashMapUnmanaged(SnapshotKey, bool);

fn lastUsageTuple(event: TokenEventRecord) UsageTuple {
    return .{
        event.last_input_tokens,  event.last_cached_input_tokens,
        event.last_output_tokens, event.last_reasoning_output_tokens,
        event.last_total_tokens,
    };
}

/// After the whole rollout is parsed, drops each cumulative token_count row
/// whose usage per-request records already carry; line position never decides.
/// In a rollout with records, in line order:
/// 1. A usage-less snapshot (no total and no last counter) is kept and changes
///    no state.
/// 2. A snapshot whose key an earlier snapshot had re-reports that usage. It
///    takes the first occurrence's decision and consumes no record, whatever
///    rows lie between them.
/// 3. Otherwise a compaction marker (zero last usage with a positive last
///    total) is dropped.
/// 4. Otherwise a snapshot whose last usage equals the usage of a usable record
///    not yet matched (one record per snapshot, before or after it) consumes
///    that record and is dropped.
/// 5. Otherwise it is kept, so usage no record covers stays.
/// A rollout without records is unchanged. Every decision, and so every
/// allocation, precedes the first moved row, so failure leaves the rows intact.
fn suppressCoveredSnapshots(
    allocator: std.mem.Allocator,
    events: *std.ArrayList(TokenEventRecord),
) !void {
    var coverage: RecordCoverage = .empty;
    defer coverage.deinit(allocator);
    if (try countRecords(allocator, events.items, &coverage) == 0) return;
    const drops = try allocator.alloc(bool, events.items.len);
    defer allocator.free(drops);
    var decisions: SnapshotDecisions = .empty;
    defer decisions.deinit(allocator);
    for (events.items, drops) |event, *drop| {
        drop.* = false;
        if (event.usage_model != null) continue;
        const key = SnapshotKey.of(event);
        if (key.usageLess()) continue;
        const first = try decisions.getOrPut(allocator, key);
        if (first.found_existing) {
            drop.* = first.value_ptr.*;
            continue;
        }
        drop.* = isCompactionMarker(key) or consumeCoverage(&coverage, key.last);
        first.value_ptr.* = drop.*;
    }
    var kept: usize = 0;
    for (events.items, drops) |event, drop| {
        if (drop) {
            var dropped = event;
            dropped.deinit(allocator);
        } else {
            events.items[kept] = event;
            kept += 1;
        }
    }
    events.shrinkRetainingCapacity(kept);
}

/// Counts the per-request rows and adds each usable one's usage to `coverage`.
fn countRecords(
    allocator: std.mem.Allocator,
    events: []const TokenEventRecord,
    coverage: *RecordCoverage,
) !usize {
    var records: usize = 0;
    for (events) |event| {
        if (event.usage_model == null) continue;
        records += 1;
        if (!std.mem.eql(u8, event.quantity_state orelse "", "usable")) continue;
        const usage: UsageTuple = .{
            event.input_tokens,  event.cached_input_tokens,
            event.output_tokens, event.reasoning_output_tokens,
            event.total_tokens,
        };
        const entry = try coverage.getOrPut(allocator, usage);
        entry.value_ptr.* = if (entry.found_existing) entry.value_ptr.* + 1 else 1;
    }
    return records;
}

fn isCompactionMarker(key: SnapshotKey) bool {
    for (key.last[0..4]) |value| {
        if (!std.meta.eql(value, @as(?i64, 0))) return false;
    }
    const total = key.last[4] orelse return false;
    return total > 0;
}

fn consumeCoverage(coverage: *RecordCoverage, usage: UsageTuple) bool {
    const remaining = coverage.getPtr(usage) orelse return false;
    if (remaining.* == 0) return false;
    remaining.* -= 1;
    return true;
}

test "cumulative token snapshots become per-turn deltas" {
    var session_tokens: ?i64 = null;
    var first_turn_tokens: ?i64 = null;
    var second_turn_tokens: ?i64 = null;

    applyCumulativeToken(
        &first_turn_tokens,
        &session_tokens,
        100,
    );
    applyCumulativeToken(
        &first_turn_tokens,
        &session_tokens,
        120,
    );
    applyCumulativeToken(
        &second_turn_tokens,
        &session_tokens,
        175,
    );
    try std.testing.expectEqual(@as(i64, 120), first_turn_tokens.?);
    try std.testing.expectEqual(@as(i64, 55), second_turn_tokens.?);
    try std.testing.expectEqual(@as(i64, 175), session_tokens.?);
}

fn applyResponseItem(
    parser: *TraceParser,
    payload: std.json.ObjectMap,
    timestamp: ?[]const u8,
    line_number: usize,
) !void {
    const allocator = parser.allocator;
    const trace = parser.trace;
    const lookup = &parser.tool_lookup;
    const options = parser.options;
    const payload_type = stringField(payload, "type") orelse return;
    const is_message = std.mem.eql(u8, payload_type, "message");
    const role = stringField(payload, "role") orelse "";
    const is_user = is_message and std.mem.eql(u8, role, "user");
    if (is_user and !try recordCodexUserMessage(allocator, &trace.session, payload)) return;
    const idx = if (is_user and !parser.saw_task_started)
        try startSyntheticTurn(
            allocator,
            trace,
            trace.session.path,
            &parser.current_turn_index,
            &parser.synthetic_turns,
            timestamp,
        )
    else
        try parser.ensureAt(timestamp, stringField(payload, "turn_id"));
    if (is_message) {
        if (options.include_message_bodies) {
            try applyResponseMessage(
                allocator,
                &trace.turns.items[idx],
                payload,
                role,
                line_number,
            );
        }
        return;
    }
    if (oneOfString(payload_type, &.{ "function_call", "custom_tool_call" })) {
        try declareTool(allocator, trace, lookup, idx, payload, timestamp, line_number, options);
    } else if (oneOfString(payload_type, &.{ "function_call_output", "custom_tool_call_output" })) {
        try finalizeToolOutput(
            allocator,
            trace,
            lookup,
            idx,
            payload,
            payload_type,
            timestamp,
            line_number,
            options,
        );
    }
}

fn applyResponseMessage(
    allocator: std.mem.Allocator,
    turn: *TurnRecord,
    payload: std.json.ObjectMap,
    role: []const u8,
    line_number: usize,
) !void {
    const text = try messageTextAlloc(allocator, payload);
    defer allocator.free(text);
    if (std.mem.eql(u8, role, "user")) {
        try attachUserMessage(allocator, turn, text);
    } else if (std.mem.eql(u8, role, "assistant")) {
        try attachAssistantMessage(allocator, turn, text, line_number);
    }
}

// Borrow only public text from the parsed record. Empty blocks are still distinct parts.
const MessageTextIterator = struct {
    plain: ?[]const u8 = null,
    blocks: []const std.json.Value = &.{},

    fn init(obj: std.json.ObjectMap) MessageTextIterator {
        return switch (obj.get("content") orelse return .{}) {
            .string => |text| .{ .plain = text },
            .array => |array| .{ .blocks = array.items },
            else => .{},
        };
    }

    fn next(self: *MessageTextIterator) ?[]const u8 {
        if (self.plain) |text| {
            self.plain = null;
            return text;
        }
        while (self.blocks.len > 0) {
            const block = self.blocks[0];
            self.blocks = self.blocks[1..];
            const obj = valueObject(block) orelse continue;
            const kind = stringField(obj, "type") orelse continue;
            if (!oneOfString(kind, &.{ "input_text", "output_text", "text" })) continue;
            if (stringField(obj, "text")) |text| return text;
        }
        return null;
    }
};

fn messageTextAlloc(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ![]u8 {
    var parts = MessageTextIterator.init(obj);
    const first = parts.next() orelse return &.{};
    var rest = parts;
    var size = first.len;
    while (rest.next()) |text| {
        size = std.math.add(usize, size, text.len) catch return error.OutOfMemory;
    }
    const joined = try allocator.alloc(u8, size);
    @memcpy(joined[0..first.len], first);
    var offset = first.len;
    while (parts.next()) |text| {
        @memcpy(joined[offset..][0..text.len], text);
        offset += text.len;
    }
    std.debug.assert(offset == joined.len);
    return joined;
}

fn stripEchoView(text: []const u8) []const u8 {
    const left = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, left, "Echo:")) return text;

    const newline_index = std.mem.indexOfScalar(u8, left, '\n') orelse
        return "";
    var rest = left[newline_index + 1 ..];
    while (rest.len > 0 and rest[0] == '\r') rest = rest[1..];

    var index: usize = 0;
    while (index < rest.len and
        (rest[index] == ' ' or
            rest[index] == '\t' or
            rest[index] == '\r')) : (index += 1)
    {}
    if (index < rest.len and rest[index] == '\n') {
        rest = rest[index + 1 ..];
    }
    return rest;
}

fn isMetaUserMessage(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "# AGENTS.md instructions")) {
        return true;
    }
    if (std.mem.startsWith(u8, trimmed, "<environment_context>")) return true;
    if (std.mem.startsWith(u8, trimmed, "<INSTRUCTIONS>")) return true;
    const end = @min(trimmed.len, 200);
    return std.mem.indexOf(
        u8,
        trimmed[0..end],
        "AGENTS.md instructions",
    ) != null;
}

fn normalizeMessageTextAlloc(
    allocator: std.mem.Allocator,
    text: []const u8,
) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);

    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        if (text[index] == '\r') {
            if (index + 1 < text.len and text[index + 1] == '\n') index += 1;
            try output.append(allocator, '\n');
        } else {
            try output.append(allocator, text[index]);
        }
    }
    return allocator.dupe(
        u8,
        std.mem.trim(u8, output.items, " \t\n"),
    );
}

fn normalizeTimestampAlloc(
    allocator: std.mem.Allocator,
    timestamp: []const u8,
) ![]u8 {
    if (timestamp.len > 0 and timestamp[timestamp.len - 1] == 'Z') {
        return allocator.print(
            "{s}+00:00",
            .{timestamp[0 .. timestamp.len - 1]},
        );
    }
    return allocator.dupe(u8, timestamp);
}

fn messageMirrorDigest(
    role: []const u8,
    text: []const u8,
    turn_key: usize,
    timestamp: ?[]const u8,
) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(role);
    hasher.update("\x1f");
    hasher.update(text);
    hasher.update("\x1f");
    var number: [8]u8 = undefined;
    std.mem.writeInt(
        u64,
        &number,
        @intCast(turn_key),
        .big,
    );
    hasher.update(&number);
    hasher.update("\x1f");
    if (timestamp) |value| {
        if (value.len > 0 and value[value.len - 1] == 'Z') {
            hasher.update(value[0 .. value.len - 1]);
            hasher.update("+00:00");
        } else {
            hasher.update(value);
        }
    }
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn messageTurnKey(
    parser: *TraceParser,
    source: std.json.ObjectMap,
    entry_type: []const u8,
    role: []const u8,
) !usize {
    if (std.mem.eql(u8, role, "user") and
        ((std.mem.eql(u8, entry_type, "response_item") and
            !parser.saw_task_started) or
            std.mem.eql(u8, entry_type, "message")))
    {
        return parser.trace.turns.items.len;
    }
    return try parser.findTurn(stringField(source, "turn_id")) orelse
        parser.current_turn_index orelse parser.trace.turns.items.len;
}

fn messageTextPartsAlloc(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ![]MessageTextPart {
    var parts = std.ArrayList(MessageTextPart).empty;
    errdefer {
        for (parts.items) |*part| part.deinit(allocator);
        parts.deinit(allocator);
    }
    var texts = MessageTextIterator.init(obj);
    while (texts.next()) |text| {
        const owned = try allocator.dupe(u8, text);
        errdefer allocator.free(owned);
        try parts.append(allocator, .{ .text = owned });
    }
    return parts.toOwnedSlice(allocator);
}

test "message text parts retain one owner across allocation failures" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        checkMessagePartAllocationFailures,
        .{},
    );
}

fn checkMessagePartAllocationFailures(allocator: std.mem.Allocator) !void {
    const inputs = [_][]const u8{
        "{\"content\":\"plain\"}",
        "{\"content\":[{\"type\":\"input_text\",\"text\":\"a\"}," ++
            "{\"type\":\"output_text\",\"text\":\"b\"}]}",
    };
    for (inputs) |input| {
        const parts = try messageTextPartsFromPayloadAlloc(allocator, input);
        defer freeMessageTextParts(allocator, parts);
        try std.testing.expect(parts.len > 0);
    }
}

test "message text-part projection preserves ordered source boundaries" {
    const split =
        "{\"type\":\"message\",\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"input_text\",\"text\":\"a\"},{\"type\":\"input_text\",\"text\":\"b\"}]}";
    const joined =
        "{\"type\":\"message\",\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"input_text\",\"text\":\"ab\"}]}";
    const split_parts = try messageTextPartsFromPayloadAlloc(std.testing.allocator, split);
    defer freeMessageTextParts(std.testing.allocator, split_parts);
    const joined_parts = try messageTextPartsFromPayloadAlloc(std.testing.allocator, joined);
    defer freeMessageTextParts(std.testing.allocator, joined_parts);
    try std.testing.expectEqual(@as(usize, 2), split_parts.len);
    try std.testing.expectEqualStrings("a", split_parts[0].text);
    try std.testing.expectEqualStrings("b", split_parts[1].text);
    try std.testing.expectEqual(@as(usize, 1), joined_parts.len);
    try std.testing.expectEqualStrings("ab", joined_parts[0].text);
}

test "joined message owns only the public text and preserves empty source blocks in parts" {
    const allocator = std.testing.allocator;
    const input =
        \\{"content":[null,{"type":"input_text","text":"a\n"},{"type":"text","text":""},
        \\{"type":"thinking","text":"private"},{"type":"toolCall","text":"arguments"},
        \\{"text":"missing type"},{"type":"text","text":false},{"type":"output_text"},
        \\{"type":"output_text","text":"b"},{"type":"text","text":" c"}]}
    ;
    const parts = try messageTextPartsFromPayloadAlloc(allocator, input);
    defer freeMessageTextParts(allocator, parts);
    try std.testing.expectEqual(4, parts.len);
    for (parts, [_][]const u8{ "a\n", "", "b", " c" }) |part, expected| {
        try std.testing.expectEqualStrings(expected, part.text);
    }
    var counted = std.testing.FailingAllocator.init(allocator, .{ .resize_fail_index = 0 });
    const joined = blk: {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, input, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectError(error.OutOfMemory, messageTextAlloc(
            std.testing.failing_allocator,
            obj,
        ));
        break :blk try messageTextAlloc(counted.allocator(), obj);
    };
    defer counted.allocator().free(joined);
    try std.testing.expectEqualStrings("a\nb c", joined);
    try std.testing.expectEqual(1, counted.alloc_index);
    try std.testing.expectEqual(joined.len, counted.allocated_bytes);
}

pub fn previewAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = @min(trimmed.len, 120);
    return allocator.dupe(u8, trimmed[0..end]);
}

/// Uncapped parsing appends tools only, so owned call-ID bytes remain stable.
/// Capped parsing keeps its existing bounded reverse scan across ordered removals.
const ToolLookup = struct {
    // Small scans avoid populating allocator size classes for a short-lived index.
    const scan_tools_max: usize = 64;
    enabled: bool,
    promoted: bool = false,
    by_call_id: std.StringHashMapUnmanaged(usize) = .empty,

    fn deinit(self: *ToolLookup, allocator: std.mem.Allocator) void {
        self.by_call_id.deinit(allocator);
    }

    fn find(self: *const ToolLookup, trace: *CanonicalSessionTrace, call_id: []const u8) ?usize {
        if (!self.promoted) return findToolByCallId(trace, call_id);
        const index = self.by_call_id.get(call_id) orelse return null;
        std.debug.assert(index < trace.tools.items.len);
        std.debug.assert(std.mem.eql(u8, trace.tools.items[index].call_id.?, call_id));
        return index;
    }

    fn remember(
        self: *ToolLookup,
        allocator: std.mem.Allocator,
        trace: *const CanonicalSessionTrace,
    ) !void {
        if (!self.enabled) return;
        std.debug.assert(trace.tools.items.len > 0);
        if (!self.promoted) {
            if (trace.tools.items.len <= scan_tools_max) return;
            const capacity = std.math.cast(u32, trace.tools.items.len) orelse
                return error.OutOfMemory;
            try self.by_call_id.ensureTotalCapacity(allocator, capacity);
            for (trace.tools.items, 0..) |tool, index| {
                const call_id = tool.call_id orelse continue;
                self.by_call_id.putAssumeCapacity(call_id, index);
            }
            self.promoted = true;
            return;
        }
        const index = trace.tools.items.len - 1;
        const call_id = trace.tools.items[index].call_id orelse return;
        try self.by_call_id.put(allocator, call_id, index);
        std.debug.assert(self.by_call_id.count() <= trace.tools.items.len);
    }
};

fn findToolByCallId(trace: *CanonicalSessionTrace, call_id: []const u8) ?usize {
    var idx = trace.tools.items.len;
    while (idx > 0) {
        idx -= 1;
        const existing = trace.tools.items[idx].call_id orelse continue;
        if (std.mem.eql(u8, existing, call_id)) return idx;
    }
    return null;
}

fn toolCandidateIsNoBetter(
    candidate: ToolLifecycleRecord,
    current_worst: ToolLifecycleRecord,
) bool {
    const candidate_turn = candidate.turn_index orelse return true;
    const worst_turn = current_worst.turn_index orelse return false;
    return candidate_turn <= worst_turn;
}

pub fn retainNewestTools(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    max_tools: ?usize,
) !void {
    const limit = max_tools orelse return;
    if (trace.tools.items.len <= limit) return;

    // Rows enter in source order. For equal turn indexes the query engine is
    // stable, so the later equal-key row is the one that cannot reach top N.
    var discard_index: usize = 0;
    for (trace.tools.items[1..], 1..) |candidate, index| {
        if (toolCandidateIsNoBetter(candidate, trace.tools.items[discard_index])) {
            discard_index = index;
        }
    }

    var discarded = trace.tools.orderedRemove(discard_index);
    defer discarded.deinit(allocator);
    if (discarded.call_id) |id| try rememberOmittedTool(allocator, trace, null, id);
}

/// A tool discarded after insertion already contributed to its turn's count.
fn rememberOmittedTool(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    uncounted_turn: ?usize,
    call_id: []const u8,
) !void {
    if (trace.omitted_tool_call_ids.contains(call_id)) return;
    const copy = try allocator.dupe(u8, call_id);
    errdefer allocator.free(copy);
    try trace.omitted_tool_call_ids.put(allocator, copy, {});
    if (uncounted_turn) |idx| trace.turns.items[idx].tool_count += 1;
}

fn declareTool(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    lookup: *ToolLookup,
    turn_idx: usize,
    payload: std.json.ObjectMap,
    timestamp: ?[]const u8,
    line_number: usize,
    options: TraceParseOptions,
) !void {
    const call_id = stringField(payload, "call_id") orelse stringField(payload, "id") orelse return;
    if (lookup.find(trace, call_id)) |_| return;
    if (options.prefixFull(trace)) return options.omitTool(allocator, trace, turn_idx, call_id);
    if (trace.omitted_tool_call_ids.contains(call_id)) return;
    const name = if (std.mem.eql(u8, stringField(payload, "type") orelse "", "patch_apply_begin"))
        "apply_patch"
    else
        stringField(payload, "name") orelse stringField(payload, "tool_name") orelse "unknown";
    var record = try initToolRecord(allocator, trace, turn_idx, call_id);
    var record_owned = true;
    errdefer if (record_owned) record.deinit(allocator);
    record.started_at = try dupOpt(allocator, timestamp);
    record.kind = kindFromName(name);
    record.tool_name = try allocator.dupe(u8, name);
    record.namespace = try namespaceFromName(allocator, name);
    if (payload.get("arguments")) |args| {
        record.arguments_json = switch (args) {
            .string => |text| try allocator.dupe(u8, text),
            .object => try stringifyJsonValue(allocator, args),
            else => null,
        };
    }
    record.input_text = try dupOpt(allocator, stringField(payload, "input"));
    record.lifecycle_status = .declared;
    record.declared_line = @intCast(line_number);
    if (record.arguments_json) |args| try parseExecArgsIntoRecord(allocator, &record, args);
    try extractCodexToolFileOps(allocator, &record, name);
    try trace.tools.append(allocator, record);
    record_owned = false;
    try lookup.remember(allocator, trace);
    trace.turns.items[turn_idx].tool_count += 1;
    try retainNewestTools(allocator, trace, options.max_tools);
}

fn initToolRecord(
    allocator: std.mem.Allocator,
    trace: *const CanonicalSessionTrace,
    turn_idx: usize,
    call_id: []const u8,
) !ToolLifecycleRecord {
    var record = ToolLifecycleRecord{
        .path = try allocator.dupe(u8, trace.session.path),
        .turn_index = trace.turns.items[turn_idx].turn_index,
    };
    errdefer record.deinit(allocator);
    record.session_id = try dupOpt(allocator, trace.session.session_id);
    record.turn_id = try allocator.dupe(u8, trace.turns.items[turn_idx].turn_id);
    record.call_id = try allocator.dupe(u8, call_id);
    return record;
}

fn applyToolEvent(
    parser: *TraceParser,
    record: ParsedRecord,
    payload: std.json.ObjectMap,
    event_type: []const u8,
) !void {
    const turn_idx = try parser.ensure(record, stringField(payload, "turn_id"));
    if (std.mem.eql(u8, event_type, "patch_apply_begin")) {
        const id = stringField(payload, "call_id") orelse stringField(payload, "id") orelse return;
        try declareTool(
            parser.allocator,
            parser.trace,
            &parser.tool_lookup,
            turn_idx,
            payload,
            record.timestamp,
            record.line_number,
            parser.options,
        );
        const index = parser.tool_lookup.find(parser.trace, id) orelse return;
        const rec = &parser.trace.tools.items[index];
        rec.kind = .patch_apply;
        if (payload.get("changes")) |changes| try applyPatchChanges(parser.allocator, rec, changes);
        return;
    }
    try finalizeToolOutput(
        parser.allocator,
        parser.trace,
        &parser.tool_lookup,
        turn_idx,
        payload,
        event_type,
        record.timestamp,
        record.line_number,
        parser.options,
    );
}

fn finalizeToolOutput(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    lookup: *ToolLookup,
    turn_idx: usize,
    payload: std.json.ObjectMap,
    event_type: []const u8,
    timestamp: ?[]const u8,
    line_number: usize,
    options: TraceParseOptions,
) !void {
    const call_id = stringField(payload, "call_id") orelse
        stringField(payload, "id") orelse event_type;
    const idx = lookup.find(trace, call_id) orelse blk: {
        if (options.prefixFull(trace))
            return options.omitTool(allocator, trace, turn_idx, call_id);
        if (trace.omitted_tool_call_ids.contains(call_id)) return;
        try inferToolRecord(
            allocator,
            trace,
            lookup,
            turn_idx,
            call_id,
            timestamp,
            options.max_tools,
        );
        if (trace.omitted_tool_call_ids.contains(call_id)) return;
        const retained_index = lookup.find(trace, call_id) orelse return;
        break :blk retained_index;
    };
    var rec = &trace.tools.items[idx];
    rec.kind = kindFromEndEvent(event_type, rec.tool_name);
    rec.finalized_line = @intCast(line_number);
    if (timestamp) |ts| try replaceOpt(allocator, &rec.completed_at, ts);
    const occurrence = if (trace.occurrences.items.len > 0)
        &trace.occurrences.items[trace.occurrences.items.len - 1]
    else
        null;
    const source = ToolOutputSource{
        .include_parts = options.include_tool_output_parts or
            options.inspect_tool_output_failures,
        .encode_parts = options.include_tool_output_parts,
        .line_number = line_number,
        .timestamp = timestamp,
        .source_event_id = if (occurrence) |value|
            if (value.line_number == line_number) value.sourceEventId() else null
        else
            null,
    };
    try applyToolOutput(allocator, rec, payload, source);
    rec.lifecycle_status = completedToolStatus(rec.exit_code, boolField(payload, "success"));
}

fn inferToolRecord(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    lookup: *ToolLookup,
    turn_idx: usize,
    call_id: []const u8,
    timestamp: ?[]const u8,
    max_tools: ?usize,
) !void {
    var record = try initToolRecord(allocator, trace, turn_idx, call_id);
    var record_owned = true;
    errdefer if (record_owned) record.deinit(allocator);
    record.completed_at = try dupOpt(allocator, timestamp);
    record.lifecycle_status = .inferred;
    try trace.tools.append(allocator, record);
    record_owned = false;
    try lookup.remember(allocator, trace);
    trace.turns.items[turn_idx].tool_count += 1;
    try retainNewestTools(allocator, trace, max_tools);
}

fn applyToolOutput(
    allocator: std.mem.Allocator,
    rec: *ToolLifecycleRecord,
    payload: std.json.ObjectMap,
    source: ToolOutputSource,
) !void {
    try applyToolOutputText(allocator, rec, payload, source);
    if (stringField(payload, "command")) |v| try replaceOpt(allocator, &rec.command_text, v);
    if (stringField(payload, "cwd")) |v| try replaceOpt(allocator, &rec.cwd, v);
    if (intField(payload, "exit_code")) |v| rec.exit_code = v;
    if (intField(payload, "duration_ms")) |v| rec.duration_ms = v;
    if (intField(payload, "duration_secs")) |v| {
        if (durationMilliseconds(v)) |ms| rec.duration_ms = ms;
    }
    if (objectField(payload, "invocation")) |inv| {
        if (stringField(inv, "server")) |v| try replaceOpt(allocator, &rec.mcp_server, v);
        if (stringField(inv, "tool")) |v| try replaceOpt(allocator, &rec.mcp_tool, v);
    }
    if (boolField(payload, "success")) |v| rec.patch_success = v;
    if (payload.get("changes")) |changes| try applyPatchChanges(allocator, rec, changes);
    if (stringField(payload, "query")) |v| try replaceOpt(allocator, &rec.web_query, v);
    if (objectField(payload, "action")) |action| {
        if (stringField(action, "url")) |v| try replaceOpt(allocator, &rec.web_url, v);
    }
    if (stringField(payload, "prompt")) |v| try replaceOpt(allocator, &rec.image_prompt, v);
}

const ToolOutputSource = struct {
    include_parts: bool,
    encode_parts: bool,
    source_event_id: ?[]const u8,
    line_number: usize,
    timestamp: ?[]const u8,
};

const ReportedProcessStatus = enum { completed, failed, running, unknown };

const ReportedProcessResult = struct {
    // This pointer addresses the JSON decoded from one complete text part.
    json_pointer: []const u8,
    process_status: ReportedProcessStatus,
    exit_code: ?i64,
    session_id: ?i64,
    chunk_id: ?[]const u8,
    wall_time_seconds: f64,
    output: []const u8,
    is_error: ?bool,
};

fn applyToolOutputText(
    allocator: std.mem.Allocator,
    rec: *ToolLifecycleRecord,
    payload: std.json.ObjectMap,
    source: ToolOutputSource,
) !void {
    const field = for ([_][]const u8{ "output", "aggregated_output", "stdout" }) |key| {
        if (payload.get(key)) |value| {
            if (value == .string or value == .array) break key;
        }
    } else {
        try replaceOpt(allocator, &rec.output_text, "");
        return;
    };
    const value = payload.get(field).?;
    const decode_processes = source.include_parts and isProcessResultWrapper(rec.tool_name);
    if (value == .string) {
        try replaceOpt(allocator, &rec.output_text, value.string);
        if (decode_processes) {
            const pointer = try allocator.print("/{s}", .{field});
            defer allocator.free(pointer);
            try appendToolOutputPart(allocator, rec, source, pointer, value.string, true, null);
        }
        return;
    }
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var text_count: usize = 0;
    for (value.array.items, 0..) |block, index| {
        const object = valueObject(block) orelse continue;
        if (!oneOfString(stringField(object, "type") orelse "", &.{
            "text", "input_text", "output_text",
        })) continue;
        const text = stringField(object, "text") orelse continue;
        if (text_count > 0) try output.append(allocator, '\n');
        try output.appendSlice(allocator, text);
        text_count += 1;
        if (source.include_parts) {
            const pointer = try allocator.print("/{s}/{d}/text", .{ field, index });
            defer allocator.free(pointer);
            try appendToolOutputPart(
                allocator,
                rec,
                source,
                pointer,
                text,
                decode_processes,
                object,
            );
        }
    }
    try replaceOpt(allocator, &rec.output_text, output.items);
}

fn isProcessResultWrapper(name: ?[]const u8) bool {
    // These wrappers may return text(exec_command(...)) or text(write_stdin(...)).
    // A command's stdout, messages, and arbitrary nested objects are not results.
    return oneOfString(name orelse "", &.{ "functions.exec", "exec", "functions.wait", "wait" });
}

fn appendToolOutputPart(
    allocator: std.mem.Allocator,
    rec: *ToolLifecycleRecord,
    source: ToolOutputSource,
    pointer: []const u8,
    text: []const u8,
    decode_processes: bool,
    block: ?std.json.ObjectMap,
) !void {
    // Scratch is bounded by this source text part. Returned JSON owns all bytes;
    // no parsed strings survive the current source record's lifetime.
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const temporary = scratch.allocator();
    const results = if (decode_processes)
        try reportedProcessResults(temporary, text)
    else
        &.{};
    const code = if (block) |obj| exactIntegerField(obj, "exit_code") else null;
    const failed = if (block) |obj| boolField(obj, "is_error") else null;
    if (source.encode_parts) {
        const json = try serializeToolOutputPartAlloc(
            allocator,
            source,
            pointer,
            text,
            results,
            code,
            failed,
        );
        errdefer allocator.free(json);
        try rec.output_parts.append(allocator, json);
    }
    if ((code orelse 0) != 0 or failed == true) rec.failed_part_seen = true;
    for (results) |result| {
        if ((result.exit_code orelse 0) != 0 or result.is_error == true) {
            rec.failed_part_seen = true;
        }
    }
}

fn reportedProcessResults(
    temporary: std.mem.Allocator,
    text: []const u8,
) ![]const ReportedProcessResult {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or (trimmed[0] != '{' and trimmed[0] != '[')) return &.{};
    const value = fast_json.parseValueLeaky(temporary, trimmed) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return &.{},
    };
    var results: std.ArrayList(ReportedProcessResult) = .empty;
    switch (value) {
        .object => |object| {
            if (reportedProcessResult(object, "")) |result| try results.append(temporary, result);
        },
        .array => |array| for (array.items, 0..) |item, index| {
            const object = valueObject(item) orelse continue;
            var result = reportedProcessResult(object, "") orelse continue;
            result.json_pointer = try temporary.print("/{d}", .{index});
            try results.append(temporary, result);
        },
        else => {},
    }
    return results.items;
}

fn reportedProcessResult(
    object: std.json.ObjectMap,
    pointer: []const u8,
) ?ReportedProcessResult {
    const output = stringField(object, "output") orelse return null;
    const elapsed = object.get("wall_time_seconds") orelse return null;
    const seconds: f64 = switch (elapsed) {
        .integer => |value| @floatFromInt(value),
        .float => |value| value,
        else => return null,
    };
    if (!std.math.isFinite(seconds) or seconds < 0) return null;
    if (object.get("chunk_id") == null and object.get("exit_code") == null and
        object.get("session_id") == null) return null;
    const exit = exactIntegerField(object, "exit_code");
    const session = exactIntegerField(object, "session_id");
    const status: ReportedProcessStatus = if (exit) |code|
        if (code == 0) .completed else .failed
    else if (session != null and
        (object.get("exit_code") == null or object.get("exit_code").? == .null))
        .running
    else
        .unknown;
    return .{
        .json_pointer = pointer,
        .process_status = status,
        .exit_code = exit,
        .session_id = session,
        .chunk_id = stringField(object, "chunk_id"),
        .wall_time_seconds = seconds,
        .output = output,
        .is_error = boolField(object, "is_error"),
    };
}

fn exactIntegerField(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |integer| integer,
        else => null,
    };
}

pub fn finishToolOutputParts(allocator: std.mem.Allocator, rec: *ToolLifecycleRecord) !void {
    if (rec.output_parts.items.len == 0) return;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var encoded_bytes: usize = 1 + rec.output_parts.items.len;
    for (rec.output_parts.items) |part| encoded_bytes += part.len;
    try output.ensureTotalCapacityPrecise(allocator, encoded_bytes);
    try output.append(allocator, '[');
    for (rec.output_parts.items, 0..) |part, index| {
        if (index > 0) try output.append(allocator, ',');
        try output.appendSlice(allocator, part);
    }
    try output.append(allocator, ']');
    rec.output_parts_json = try output.toOwnedSlice(allocator);
    for (rec.output_parts.items) |part| allocator.free(part);
    rec.output_parts.deinit(allocator);
    rec.output_parts = .empty;
}

fn nestedOutputFixture(allocator: std.mem.Allocator) !CanonicalSessionTrace {
    return parseSessionTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        allocator,
        "libs/trace_core/testdata/nested_tool_outputs.jsonl",
        .{ .include_raw = true, .ongoing_threshold_secs = 0 },
    );
}

test "tool failure evidence does not depend on encoding output parts" {
    const allocator = std.testing.allocator;
    var encoded = try nestedOutputFixture(allocator);
    defer encoded.deinit(allocator);
    var inspected = try parseSessionTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        allocator,
        "libs/trace_core/testdata/nested_tool_outputs.jsonl",
        .{
            .ongoing_threshold_secs = 0,
            .include_occurrences = false,
            .include_tool_output_parts = false,
            .inspect_tool_output_failures = true,
        },
    );
    defer inspected.deinit(allocator);
    try std.testing.expectEqual(encoded.tools.items.len, inspected.tools.items.len);
    for (encoded.tools.items, inspected.tools.items) |*want, *got| {
        try std.testing.expectEqual(want.hasFailedOutputPart(), got.hasFailedOutputPart());
        try std.testing.expectEqual(want.lifecycle_status, got.lifecycle_status);
        try std.testing.expectEqual(want.exit_code, got.exit_code);
        try std.testing.expect(got.output_parts_json == null);
    }
}

test "sparse occurrences keep the identity of every occurrence they retain" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const source =
        \\{"type":"session_meta","payload":{"id":"s"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t"}}
        \\{"type":"response_item","payload":{"type":"reasoning","summary":[]}}
        \\{"type":"event_msg","payload":{"type":"user_message","message":"question"}}
        \\{"type":"event_msg","payload":{"type":"item_completed","turn_id":"t","item":{}}}
        \\{"type":"event_msg","payload":{"type":"agent_message","message":"answer"}}
        \\
    ;
    var every = try parseSessionTraceBytes(io, allocator, "s.jsonl", source, 0, .{
        .ongoing_threshold_secs = 0,
    });
    defer every.deinit(allocator);
    var sparse = try parseSessionTraceBytes(io, allocator, "s.jsonl", source, 0, .{
        .ongoing_threshold_secs = 0,
        .sparse_occurrences = true,
    });
    defer sparse.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), sparse.occurrences_omitted);
    try std.testing.expectEqual(every.occurrences.items.len, sparse.occurrences.items.len + 2);
    var next: usize = 0;
    for (every.occurrences.items) |*want| {
        if (next == sparse.occurrences.items.len) break;
        const got = &sparse.occurrences.items[next];
        if (want.ordinal != got.ordinal) continue;
        try std.testing.expectEqualSlices(u8, &want.source_event_id, &got.source_event_id);
        try std.testing.expectEqual(want.line_number, got.line_number);
        try std.testing.expectEqual(want.turn_index, got.turn_index);
        try std.testing.expectEqualDeep(want.text, got.text);
        next += 1;
    }
    try std.testing.expectEqual(sparse.occurrences.items.len, next);
}

test "nested process results retain independent status and source attribution" {
    const allocator = std.testing.allocator;
    var trace = try nestedOutputFixture(allocator);
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 6), trace.tools.items.len);
    for (trace.tools.items, 0..) |*entry, i| {
        try std.testing.expectEqual(i < 2, entry.hasFailedOutputPart());
    }
    try std.testing.expectEqual(@as(i64, 6), trace.turns.items[0].tool_count);
    const tool = trace.tools.items[0];
    try std.testing.expectEqual(@as(?i64, 0), tool.exit_code);
    try std.testing.expectEqual(ToolLifecycleStatus.completed, tool.lifecycle_status);
    try std.testing.expect(std.mem.indexOf(u8, tool.output_text.?, "UnavailableWorktree") != null);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        tool.output_parts_json.?,
        .{},
    );
    defer parsed.deinit();
    const parts = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings(
        trace.occurrences.items[3].sourceEventId(),
        stringField(parts[0].object, "source_event_id").?,
    );
    try std.testing.expectEqualStrings(
        "/output/0/text",
        stringField(parts[0].object, "payload_pointer").?,
    );
    const failed = parts[0].object.get("process_results").?.array.items[0].object;
    try std.testing.expectEqual(@as(?i64, 3), intField(failed, "exit_code"));
    try std.testing.expectEqualStrings("failed", stringField(failed, "process_status").?);
    const batch = parts[1].object.get("process_results").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), batch.len);
    try std.testing.expectEqual(@as(?i64, 0), intField(batch[0].object, "exit_code"));
    try std.testing.expectEqualStrings("/0", stringField(batch[0].object, "json_pointer").?);
    try std.testing.expectEqualStrings("/1", stringField(batch[1].object, "json_pointer").?);
    try std.testing.expectEqualStrings(
        "unknown",
        stringField(batch[1].object, "process_status").?,
    );
    try std.testing.expect(batch[1].object.get("exit_code").? == .null);
    const raw = trace.occurrences.items[3].raw_json.?;
    try std.testing.expect(std.mem.indexOf(u8, raw, "synthetic-fixture") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "ledger-failure") != null);
}

test "yield and completion retain separate observations without invented process calls" {
    const allocator = std.testing.allocator;
    var trace = try nestedOutputFixture(allocator);
    defer trace.deinit(allocator);
    const tool = trace.tools.items[1];
    try std.testing.expect(tool.exit_code == null);
    try std.testing.expectEqual(@as(?i64, 7), tool.finalized_line);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        tool.output_parts_json.?,
        .{},
    );
    defer parsed.deinit();
    const parts = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqual(@as(?i64, 6), intField(parts[0].object, "line_number"));
    try std.testing.expectEqual(@as(?i64, 7), intField(parts[1].object, "line_number"));
    for (parts, 5..) |part, line_index| {
        try std.testing.expectEqualStrings(
            trace.occurrences.items[line_index].sourceEventId(),
            stringField(part.object, "source_event_id").?,
        );
    }
    const running = parts[0].object.get("process_results").?.array.items[0].object;
    const finished = parts[1].object.get("process_results").?.array.items[0].object;
    try std.testing.expectEqualStrings("running", stringField(running, "process_status").?);
    try std.testing.expectEqual(@as(?i64, 41), intField(running, "session_id"));
    try std.testing.expect(running.get("exit_code").? == .null);
    try std.testing.expectEqualStrings("failed", stringField(finished, "process_status").?);
    try std.testing.expectEqual(@as(?i64, 7), intField(finished, "exit_code"));
    var waited = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trace.tools.items[2].output_parts_json.?,
        .{},
    );
    defer waited.deinit();
    const wait_parts = waited.value.array.items;
    try std.testing.expectEqual(
        @as(usize, 0),
        wait_parts[0].object.get("process_results").?.array.items.len,
    );
    const waiting = wait_parts[1].object.get("process_results").?.array.items[0].object;
    try std.testing.expectEqualStrings("running", stringField(waiting, "process_status").?);
}

test "readback and quoted examples do not become additional executions" {
    const allocator = std.testing.allocator;
    var trace = try nestedOutputFixture(allocator);
    defer trace.deinit(allocator);
    var readback = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trace.tools.items[3].output_parts_json.?,
        .{},
    );
    defer readback.deinit();
    const results = readback.value.array.items[0].object.get("process_results").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(?i64, 0), intField(results[0].object, "exit_code"));
    try std.testing.expect(std.mem.indexOf(
        u8,
        stringField(results[0].object, "output").?,
        "previous-command",
    ) != null);
    var quoted = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trace.tools.items[4].output_parts_json.?,
        .{},
    );
    defer quoted.deinit();
    for (quoted.value.array.items[0..2]) |part| {
        try std.testing.expectEqual(
            @as(usize, 0),
            part.object.get("process_results").?.array.items.len,
        );
    }
    for (quoted.value.array.items[2..]) |part| {
        const unknown = part.object.get("process_results").?.array.items[0].object;
        try std.testing.expectEqualStrings("unknown", stringField(unknown, "process_status").?);
        try std.testing.expect(unknown.get("exit_code").? == .null);
    }
    var documentation = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trace.tools.items[5].output_parts_json.?,
        .{},
    );
    defer documentation.deinit();
    try std.testing.expectEqual(
        @as(usize, 0),
        documentation.value.array.items[0].object.get("process_results").?.array.items.len,
    );
}

test "text block normalization preserves text and non-text source payloads" {
    const input =
        \\{"type":"response_item","payload":{"type":"function_call","call_id":"text","name":"read_file"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"text","output":[{"type":"text","text":"one"},{"type":"image","data":"retained"},{"type":"output_text","text":""},{"type":"input_text","text":"two"},{"type":"text","text":7}]}}
    ;
    const allocator = std.testing.allocator;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "text.jsonl", input, 0, .{});
    defer trace.deinit(allocator);
    try std.testing.expectEqualStrings("one\n\ntwo", trace.tools.items[0].output_text.?);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trace.tools.items[0].output_parts_json.?,
        .{},
    );
    defer parsed.deinit();
    const parts = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings(
        "/output/3/text",
        stringField(parts[2].object, "payload_pointer").?,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        trace.occurrences.items[1].payload_json.?,
        "retained",
    ) != null);
    var text_only = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "text.jsonl",
        input,
        0,
        .{ .include_tool_output_parts = false, .include_occurrences = false },
    );
    defer text_only.deinit(allocator);
    try std.testing.expectEqualStrings("one\n\ntwo", text_only.tools.items[0].output_text.?);
    try std.testing.expect(text_only.tools.items[0].output_parts_json == null);
}

test "reported process envelopes reject quoted nested malformed and invalid transport data" {
    const rejected = [_][]const u8{
        "Example: {\"exit_code\":0,\"wall_time_seconds\":1,\"output\":\"example\"}",
        "```json\n{\"exit_code\":0,\"wall_time_seconds\":1,\"output\":\"example\"}\n```",
        "{\"example\":{\"exit_code\":0,\"wall_time_seconds\":1,\"output\":\"example\"}}",
        "[[{\"exit_code\":0,\"wall_time_seconds\":1,\"output\":\"example\"}]]",
        "{\"exit_code\":0,\"output\":\"missing duration\"}",
        "{\"exit_code\":0,\"wall_time_seconds\":-1,\"output\":\"bad duration\"}",
        "{\"exit_code\":0,\"wall_time_seconds\":true,\"output\":\"bad duration\"}",
        "{\"exit_code\":0,\"wall_time_seconds\":1,\"output\":7}",
        "{\"exit_code\":0,\"exit_code\":3,\"wall_time_seconds\":1,\"output\":\"duplicate\"}",
        "{\"exit_code\":0,\"wall_time_seconds\":1,\"output\":",
    };
    for (rejected) |text| {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        try std.testing.expectEqual(
            @as(usize, 0),
            (try reportedProcessResults(scratch.allocator(), text)).len,
        );
    }
}

test "missing null and invalid process exit statuses remain unknown" {
    const exits = [_][]const u8{ "null", "true", "\"0\"", "0.5", "1e100" };
    for (exits) |exit| {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        const text = try allocator.print(
            "{{\"exit_code\":{s},\"wall_time_seconds\":0,\"output\":\"unknown\"}}",
            .{exit},
        );
        const results = try reportedProcessResults(allocator, text);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(ReportedProcessStatus.unknown, results[0].process_status);
        try std.testing.expect(results[0].exit_code == null);
    }
}

test "full parses serialize records nested past the std.json depth limit" {
    const depth = 300;
    const nest: [depth]u8 = @splat('[');
    const deep = nest ++ "1" ++ @as([depth]u8, @splat(']'));
    const step = "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"view_file\"," ++
        "\"args\":{\"x\":" ++ deep ++ "}}]";
    const antigravity = "brain/10000000-0000-4000-8000-000000000001/.system_generated/logs/" ++
        "transcript_full.jsonl";
    const claude = "{\"type\":\"assistant\",\"uuid\":\"a\",\"parentUuid\":null," ++
        "\"sessionId\":\"10000000-0000-4000-8000-000000000001\",\"version\":\"2.1.0\"," ++
        "\"cwd\":\"/r\",\"timestamp\":\"2026-12-01T10:00:00Z\",\"isSidechain\":false," ++
        "\"message\":{\"id\":\"m\",\"type\":\"message\",\"role\":\"assistant\"," ++
        "\"model\":\"claude-x\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t\"," ++
        "\"name\":\"Bash\",\"input\":{\"x\":" ++ deep ++ "}}],\"stop_reason\":\"tool_use\"}}\n";
    const cases = [_]struct { path: []const u8, line: []const u8 }{
        .{ .path = antigravity, .line = step ++ "}\n" },
        .{ .path = antigravity, .line = step ++ ",\"thinking\":\"t\"}\n" },
        .{ .path = "10000000-0000-4000-8000-000000000001.jsonl", .line = claude },
    };
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        const options = TraceParseOptions{ .sidecar_dir = tmp.dir };
        const io = std.testing.io;
        var trace = try parseSessionTraceBytes(io, allocator, case.path, case.line, 0, options);
        defer trace.deinit(allocator);
        const arguments = trace.tools.items[0].arguments_json.?;
        try std.testing.expectEqualStrings("{\"x\":" ++ deep ++ "}", arguments);
        const payload = trace.occurrences.items[0].payload_json.?;
        try std.testing.expect(std.mem.indexOf(u8, payload, arguments) != null);
    }
}

test "nested output ownership survives every allocation failure" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        exerciseNestedOutputOwnership,
        .{},
    );
}

fn exerciseNestedOutputOwnership(allocator: std.mem.Allocator) !void {
    const input =
        \\{"type":"response_item","payload":{"type":"custom_tool_call","call_id":"batch","name":"functions.exec"}}
        \\{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"batch","output":[{"type":"text","text":"[{\"exit_code\":0,\"wall_time_seconds\":1,\"output\":\"ok\"},{\"session_id\":7,\"wall_time_seconds\":1,\"output\":\"running\"}]"},{"type":"text","text":"plain"}]}}
        \\{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"batch","output":"{\"exit_code\":3,\"wall_time_seconds\":1,\"output\":\"failed\"}"}}
    ;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "oom.jsonl", input, 0, .{});
    defer trace.deinit(allocator);
    try std.testing.expect(trace.tools.items[0].output_parts_json != null);
    try std.testing.expect(trace.tools.items[0].exit_code == null);
}

fn completedToolStatus(exit_code: ?i64, success: ?bool) ToolLifecycleStatus {
    if (exit_code) |code| return if (code == 0) .completed else .failed;
    if (success) |ok| return if (ok) .completed else .failed;
    return .completed;
}

fn parseExecArgsIntoRecord(
    allocator: std.mem.Allocator,
    record: *ToolLifecycleRecord,
    args: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = fast_json.parseValueLeaky(arena.allocator(), args) catch |err| {
        if (err == error.OutOfMemory) return err;
        return;
    };
    const obj = valueObject(parsed) orelse return;
    if (stringField(obj, "cmd")) |v| try replaceOpt(allocator, &record.command_text, v);
    if (stringField(obj, "command")) |v| try replaceOpt(allocator, &record.command_text, v);
    if (stringField(obj, "cwd")) |v| try replaceOpt(allocator, &record.cwd, v);
    if (record.kind == .patch_apply) {
        for ([_][]const u8{ "input", "patch" }) |key| {
            const patch = stringField(obj, key) orelse continue;
            try extractApplyPatchPaths(allocator, record, patch);
        }
    }
}

const WorkerEvent = enum { collab_agent_spawn_end, sub_agent_activity };

const spawn_declaration_kinds = [_][]const u8{ "function_call", "custom_tool_call" };

const WorkerGraphParser = struct {
    pending: std.StringHashMapUnmanaged(?usize) = .empty,

    fn deinit(self: *WorkerGraphParser, allocator: std.mem.Allocator) void {
        var keys = self.pending.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.pending.deinit(allocator);
    }

    fn apply(
        self: *WorkerGraphParser,
        allocator: std.mem.Allocator,
        trace: *CanonicalSessionTrace,
        record: ParsedRecord,
        turn_index: ?usize,
        boundary: HistoryBoundary,
        ordinal_valid: bool,
    ) !void {
        if (boundary.kind == .copied_prefix and record.isInherited(trace.session)) return;
        if (!ordinal_valid) return;
        const payload = record.payload orelse record.root;
        const kind = stringField(payload, "type") orelse "";
        if (std.mem.eql(u8, record.root_type orelse "", "event_msg")) {
            const event = std.meta.stringToEnum(WorkerEvent, kind) orelse return;
            const started = std.mem.eql(u8, stringField(payload, "kind") orelse "", "started");
            if (event == .sub_agent_activity and !started) return;
            return appendSpawnGraphEdge(allocator, trace, payload, record, turn_index, null);
        }
        const legacy = record.root_type == null and record.payload == null;
        const declaration = oneOfString(kind, &spawn_declaration_kinds) or
            legacy and (payload.contains("arguments") or payload.contains("input"));
        const result = oneOfString(kind, &.{ "function_call_output", "custom_tool_call_output" }) or
            legacy and payload.contains("output");
        const call_id = stringField(payload, "call_id") orelse return;
        const name = stringField(payload, "name") orelse "";
        if (declaration and kindFromName(name) == .spawn_agent and
            !self.pending.contains(call_id))
        {
            const key = try allocator.dupe(u8, call_id);
            errdefer allocator.free(key);
            try self.pending.put(allocator, key, turn_index);
        }
        if (result) if (payload.get("output")) |output| {
            const pending = self.pending.fetchRemove(call_id) orelse return;
            defer allocator.free(pending.key);
            if (boolField(payload, "success") == false) return;
            try applyOutput(allocator, trace, output, call_id, record, pending.value);
        };
    }

    fn applyOutput(
        allocator: std.mem.Allocator,
        trace: *CanonicalSessionTrace,
        output: std.json.Value,
        call_id: []const u8,
        record: ParsedRecord,
        turn_index: ?usize,
    ) !void {
        if (output == .array) {
            for (output.array.items) |item| {
                const block = valueObject(item) orelse continue;
                if (!oneOfString(stringField(block, "type") orelse "", &.{
                    "text", "input_text", "output_text",
                })) continue;
                try applyOutputText(
                    allocator,
                    trace,
                    stringField(block, "text") orelse continue,
                    call_id,
                    record,
                    turn_index,
                );
            }
            return;
        }
        if (output != .string) return;
        try applyOutputText(allocator, trace, output.string, call_id, record, turn_index);
    }

    fn applyOutputText(
        allocator: std.mem.Allocator,
        trace: *CanonicalSessionTrace,
        output: []const u8,
        call_id: []const u8,
        record: ParsedRecord,
        turn_index: ?usize,
    ) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const parsed = fast_json.parseValueLeaky(arena.allocator(), output) catch |err| {
            if (err == error.OutOfMemory) return err;
            return;
        };
        const payload = valueObject(parsed) orelse return;
        if (payload.contains("error") or boolField(payload, "success") == false) return;
        if (stringField(payload, "agent_id") == null and
            stringField(payload, "task_name") == null) return;
        try appendSpawnGraphEdge(allocator, trace, payload, record, turn_index, call_id);
    }
};

fn workerRecordUnlocated(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    record: ParsedRecord,
) !bool {
    const boundary_missing = trace.session.subagent_history_start_ordinal == null;
    if (boundary_missing and trace.session.forked_from_session_id == null) return false;
    if (!boundary_missing and record.ordinal() != null) return false;
    const missing = if (boundary_missing) "inherited-history boundary" else "rollout ordinal";
    const warning = try allocator.print(
        "{s}:{d}: missing or invalid {s}; worker ownership is unresolved",
        .{ trace.session.path, record.line_number, missing },
    );
    errdefer allocator.free(warning);
    try trace.warnings.append(allocator, warning);
    return true;
}

fn appendSpawnGraphEdge(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    payload: std.json.ObjectMap,
    record: ParsedRecord,
    turn_index: ?usize,
    call_id: ?[]const u8,
) !void {
    const worker_id = stringField(payload, "new_thread_id") orelse
        stringField(payload, "worker_session_id") orelse
        stringField(payload, "agent_thread_id") orelse stringField(payload, "agent_id");
    const agent_path = stringField(payload, "agent_path") orelse stringField(payload, "task_name");
    if (worker_id == null and agent_path == null) return;
    if (boolField(payload, "success") == false) return;
    if (try workerRecordUnlocated(allocator, trace, record)) return;
    var edge = SessionGraphEdge{
        .parent_path = try allocator.dupe(u8, trace.session.path),
    };
    errdefer edge.deinit(allocator);
    edge.parent_session_id = try dupOpt(
        allocator,
        stringField(payload, "sender_thread_id") orelse trace.session.session_id,
    );
    const owned = sameOptionalString(edge.parent_session_id, trace.session.session_id);
    if (!owned) {
        freeOpt(allocator, edge.parent_path);
        edge.parent_path = null;
    }
    edge.worker_session_id = try dupOpt(allocator, worker_id);
    edge.agent_path = try dupOpt(allocator, agent_path);
    edge.call_id = try dupOpt(
        allocator,
        call_id orelse stringField(payload, "call_id") orelse stringField(payload, "event_id"),
    );
    edge.agent_nickname = try dupOpt(allocator, stringField(payload, "agent_nickname") orelse
        stringField(payload, "new_agent_nickname") orelse stringField(payload, "nickname"));
    edge.agent_role = try dupOpt(allocator, stringField(payload, "agent_role") orelse
        stringField(payload, "new_agent_role"));
    edge.model = try dupOpt(allocator, stringField(payload, "model"));
    const effort = stringField(payload, "reasoning_effort") orelse stringField(payload, "effort");
    edge.reasoning_effort = try dupOpt(allocator, effort);
    edge.spawned_at = try dupOpt(allocator, record.timestamp);
    if (stringField(payload, "prompt")) |v| edge.prompt_preview = try previewAlloc(allocator, v);
    edge.worker_status = try dupOpt(allocator, stringField(payload, "status"));
    if (try retainWorkerEdge(allocator, trace, edge) and owned) {
        trace.session.spawned_worker_count += 1;
        if (turn_index) |index| trace.turns.items[index].spawned_worker_count += 1;
    }
}

fn appendMetadataWorkerEdge(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    meta: std.json.ObjectMap,
) !void {
    const parent = trace.session.control_parent_session_id orelse return;
    const child = trace.session.session_id orelse return;
    const source = workerSource(meta) orelse meta;
    var edge = SessionGraphEdge{};
    errdefer edge.deinit(allocator);
    edge.parent_session_id = try allocator.dupe(u8, parent);
    edge.worker_session_id = try allocator.dupe(u8, child);
    edge.worker_path = try allocator.dupe(u8, trace.session.path);
    edge.agent_path = try dupOpt(allocator, stringField(meta, "agent_path") orelse
        stringField(source, "agent_path"));
    edge.agent_nickname = try dupOpt(allocator, stringField(meta, "agent_nickname") orelse
        stringField(source, "agent_nickname"));
    edge.agent_role = try dupOpt(allocator, stringField(meta, "agent_role") orelse
        stringField(source, "agent_role"));
    edge.model = try dupOpt(allocator, trace.session.model);
    edge.spawned_at = try dupOpt(allocator, stringField(meta, "timestamp") orelse
        trace.session.start_time);
    _ = try retainWorkerEdge(allocator, trace, edge);
}

fn retainWorkerEdge(
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    edge: SessionGraphEdge,
) !bool {
    for (trace.graph_edges.items) |*existing| {
        if (!sameOptionalString(existing.parent_session_id, edge.parent_session_id)) continue;
        const same_worker = equalPresent(existing.worker_session_id, edge.worker_session_id);
        const same_call = equalPresent(existing.call_id, edge.call_id);
        const conflicting_worker = existing.worker_session_id != null and
            edge.worker_session_id != null and !same_worker;
        if ((!same_worker and !same_call) or conflicting_worker) continue;
        var unused = edge;
        inline for (@typeInfo(SessionGraphEdge).@"struct".field_names) |field| {
            if (comptime @TypeOf(@field(unused, field)) != ?[]u8) continue;
            if (@field(existing, field) == null) {
                @field(existing, field) = @field(unused, field);
                @field(unused, field) = null;
            }
        }
        unused.deinit(allocator);
        return false;
    }
    try trace.graph_edges.append(allocator, edge);
    return true;
}

fn equalPresent(left: ?[]const u8, right: ?[]const u8) bool {
    return if (left) |l| if (right) |r| std.mem.eql(u8, l, r) else false else false;
}

fn sameOptionalString(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn kindFromName(name: []const u8) ToolKind {
    if (std.mem.eql(u8, name, "exec_command") or std.mem.eql(u8, name, "shell")) {
        return .exec_command;
    }
    if (std.mem.eql(u8, name, "apply_patch")) return .patch_apply;
    if (std.mem.indexOf(u8, name, "web") != null) return .web_search;
    if (std.mem.indexOf(u8, name, "image") != null) return .image_generation;
    if (oneOfString(name, &.{
        "spawn_agent", "functions.spawn_agent", "collaboration.spawn_agent",
    })) {
        return .spawn_agent;
    }
    if (std.mem.eql(u8, name, "wait_agent")) return .wait_agent;
    if (std.mem.eql(u8, name, "close_agent")) return .close_agent;
    if (std.mem.startsWith(u8, name, "mcp__")) return .mcp_tool;
    return .unknown;
}

fn kindFromEndEvent(event_type: []const u8, existing_name: ?[]u8) ToolKind {
    if (std.mem.eql(u8, event_type, "exec_command_end")) return .exec_command;
    if (std.mem.eql(u8, event_type, "mcp_tool_call_end")) return .mcp_tool;
    if (std.mem.eql(u8, event_type, "patch_apply_end")) return .patch_apply;
    if (std.mem.eql(u8, event_type, "web_search_end")) return .web_search;
    if (std.mem.eql(u8, event_type, "image_generation_end")) return .image_generation;
    if (std.mem.eql(u8, event_type, "collab_agent_spawn_end")) return .spawn_agent;
    if (std.mem.eql(u8, event_type, "collab_waiting_end")) return .wait_agent;
    if (std.mem.eql(u8, event_type, "collab_close_end")) return .close_agent;
    if (existing_name) |name| return kindFromName(name);
    return .unknown;
}

pub fn namespaceFromName(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    if (!std.mem.startsWith(u8, name, "mcp__")) return null;
    const rest = name["mcp__".len..];
    const split = std.mem.indexOf(u8, rest, "__") orelse return null;
    return try allocator.dupe(u8, rest[0..split]);
}

fn nowRealtimeNs(io: std.Io) i128 {
    return std.Io.Clock.real.now(io).nanoseconds;
}

fn bestTimestamp(root: std.json.ObjectMap) ?[]const u8 {
    if (stringField(root, "timestamp")) |v| return v;
    if (objectField(root, "payload")) |payload| {
        if (stringField(payload, "timestamp")) |v| return v;
    }
    return null;
}

fn serializeToolOutputPartAlloc(
    allocator: std.mem.Allocator,
    source: ToolOutputSource,
    pointer: []const u8,
    text: []const u8,
    results: []const ReportedProcessResult,
    code: ?i64,
    failed: ?bool,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len + 256);
    try out.appendSlice(allocator, "{\"source_event_id\":");
    if (source.source_event_id) |id|
        try fast_json.appendJsonString(&out, allocator, id)
    else
        try out.appendSlice(allocator, "null");
    try out.appendSlice(allocator, ",\"line_number\":");
    try fast_json.appendDecimalInt(&out, allocator, source.line_number);
    try out.appendSlice(allocator, ",\"timestamp\":");
    if (source.timestamp) |ts|
        try fast_json.appendJsonString(&out, allocator, ts)
    else
        try out.appendSlice(allocator, "null");
    try out.appendSlice(allocator, ",\"payload_pointer\":");
    try fast_json.appendJsonString(&out, allocator, pointer);
    try out.appendSlice(allocator, ",\"text\":");
    try fast_json.appendJsonString(&out, allocator, text);
    try out.appendSlice(allocator, ",\"process_results\":");
    if (results.len == 0) {
        try out.appendSlice(allocator, "[]");
    } else {
        const encoded = try std.json.Stringify.valueAlloc(allocator, results, .{});
        defer allocator.free(encoded);
        try out.appendSlice(allocator, encoded);
    }
    try out.appendSlice(allocator, ",\"exit_code\":");
    if (code) |c| {
        try fast_json.appendDecimalInt(&out, allocator, c);
    } else try out.appendSlice(allocator, "null");
    try out.appendSlice(allocator, ",\"is_error\":");
    if (failed) |f|
        try out.appendSlice(allocator, if (f) "true}" else "false}")
    else
        try out.appendSlice(allocator, "null}");
    return out.toOwnedSlice(allocator);
}

fn stringifyJsonValue(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return fast_json.stringifyValueAlloc(allocator, value);
}

const pi_test_trace =
    \\{"type":"session","version":3,"id":"pi-test","timestamp":"2026-10-01T10:00:00Z","cwd":"/pi-work","parentSession":"/archive/old.jsonl"}
    \\{"type":"model_change","id":"m1","parentId":null,"timestamp":"2026-10-01T10:00:01Z","provider":"moonshot","modelId":"kimi"}
    \\{"type":"thinking_level_change","id":"h1","parentId":"m1","thinkingLevel":"high"}
    \\{"type":"message","id":"u1","parentId":"h1","timestamp":"2026-10-01T10:00:02Z","message":{"role":"user","content":"first question"}}
    \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-01T10:00:03Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"PRIVATE_THOUGHT","thinkingSignature":"PRIVATE_SIGNATURE"},{"type":"text","text":"Inspecting"},{"type":"toolCall","id":"call-1","name":"bash","arguments":{"command":"printf hi"},"thoughtSignature":"PRIVATE_PI_TOOL_SIGNATURE"}],"usage":{"input":10,"cacheRead":3,"cacheWrite":4,"output":2,"reasoning":1,"totalTokens":19},"stopReason":"toolUse"}}
    \\{"type":"message","id":"r1","parentId":"a1","timestamp":"2026-10-01T10:00:04Z","message":{"role":"toolResult","toolCallId":"call-1","toolName":"bash","content":[{"type":"text","text":"failure"}],"isError":true,"details":{"exitCode":1},"durationMs":12}}
    \\{"type":"message","id":"a2","parentId":"r1","timestamp":"2026-10-01T10:00:05Z","message":{"role":"assistant","content":[{"type":"text","text":"original answer"}],"usage":{"input":20,"cacheRead":0,"cacheWrite":0,"output":4,"totalTokens":24},"stopReason":"stop"}}
    \\{"type":"message","id":"u2","parentId":"a2","timestamp":"2026-10-01T10:00:06Z","message":{"role":"user","content":"second question"}}
    \\{"type":"message","id":"a3","parentId":"u2","timestamp":"2026-10-01T10:00:07Z","message":{"role":"assistant","content":[{"type":"text","text":"second answer"}],"stopReason":"length"}}
    \\{"type":"message","id":"a4","parentId":"u1","timestamp":"2026-10-01T10:00:08Z","message":{"role":"assistant","content":[{"type":"text","text":"alternative answer"}],"usage":{"input":30,"cacheRead":0,"cacheWrite":0,"output":6,"totalTokens":36},"stopReason":"stop"}}
    \\{"type":"compaction","id":"c1","parentId":"a4","summary":"condensed","firstKeptEntryId":"u1","tokensBefore":42}
    \\{"type":"custom_message","id":"x1","parentId":"c1","content":[{"type":"text","text":"extension note"}],"customType":"test","display":true}
    \\{"type":"future_entry","id":"f1","parentId":"x1","futureData":{"kept":true}}
    \\{"type":"session_info","id":"i1","parentId":"f1","timestamp":"2026-10-01T10:00:09Z","name":"Pi test"}
;

fn piTestSummary(
    allocator: std.mem.Allocator,
    source: []const u8,
    options: TraceParseOptions,
) !CanonicalSessionTrace {
    var reader = std.Io.Reader.fixed(source);
    return parseSessionSummaryTraceReader(
        std.testing.io,
        allocator,
        "pi.jsonl",
        &reader,
        0,
        options,
    );
}

test "Pi keeps the joined prompt verbatim and trims only previews and excerpts" {
    const allocator = std.testing.allocator;
    const source =
        \\{"type":"session","version":3,"id":"joined"}
        \\{"type":"message","id":"u","parentId":null,"message":{"role":"user","content":[{"type":"text","text":" ask "},{"type":"thinking","text":"private"},{"type":"text","text":"me\n"}]}}
        \\{"type":"message","id":"t","parentId":"u","message":{"role":"toolResult","toolCallId":"call","content":"old"}}
        \\{"type":"message","id":"r","parentId":"t","message":{"role":"toolResult","toolCallId":"call","content":[{"type":"text","text":"one\n"},{"type":"text","text":" two"}]}}
    ;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "pi.jsonl", source, 0, .{});
    defer trace.deinit(allocator);
    var summary = try piTestSummary(allocator, source, .{});
    defer summary.deinit(allocator);
    try std.testing.expectEqualStrings(" ask me\n", trace.turns.items[0].user_message.?);
    try std.testing.expectEqualStrings("ask me", trace.turns.items[0].user_preview.?);
    try std.testing.expectEqualStrings("ask me", trace.session.first_user_prompt.?);
    try std.testing.expectEqualStrings("ask me", summary.session.last_user_prompt.?);
    try std.testing.expectEqualStrings("one\n two", trace.tools.items[0].output_text.?);
}

test "Pi trees retain all branches and map assistant replies and tools to their ancestors" {
    const allocator = std.testing.allocator;
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "pi.jsonl",
        pi_test_trace,
        0,
        .{ .include_raw = true },
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqual(TraceFormat.pi_session_jsonl, trace.session.source_format);
    try std.testing.expectEqualStrings("pi-test", trace.session.session_id.?);
    try std.testing.expectEqualStrings("/pi-work", trace.session.cwd.?);
    try std.testing.expectEqualStrings("pi", trace.session.originator.?);
    try std.testing.expectEqualStrings("Pi test", trace.session.thread_name.?);
    try std.testing.expectEqualStrings("kimi", trace.session.model.?);
    try std.testing.expectEqual(@as(?i64, 79), trace.session.total_tokens);
    try std.testing.expectEqual(@as(?i64, 67), trace.session.input_tokens);
    try std.testing.expectEqual(@as(?i64, 3), trace.session.cached_input_tokens);
    try std.testing.expectEqual(@as(?i64, 12), trace.session.output_tokens);
    try std.testing.expectEqual(@as(?i64, 1), trace.session.reasoning_output_tokens);
    try std.testing.expectEqual(@as(usize, 2), trace.turns.items.len);
    try std.testing.expect(trace.session.has_non_linear_branches);
    try std.testing.expectEqual(true, trace.turns.items[0].is_active_branch);
    try std.testing.expectEqual(false, trace.turns.items[1].is_active_branch);
    try std.testing.expectEqualStrings("alternative answer", trace.turns.items[0].final_answer.?);
    try std.testing.expectEqualStrings("second answer", trace.turns.items[1].final_answer.?);
    try std.testing.expectEqualStrings("high", trace.turns.items[0].reasoning_effort.?);
    try std.testing.expectEqual(@as(?usize, 10), trace.turns.items[0].final_answer_line);
    try std.testing.expectEqual(@as(?i64, 79), trace.turns.items[0].total_tokens);
    try std.testing.expectEqual(@as(?i64, null), trace.turns.items[1].total_tokens);
    try std.testing.expect(trace.turns.items[0].has_compaction);
    try std.testing.expectEqual(@as(usize, 1), trace.tools.items.len);
    const tool = trace.tools.items[0];
    try std.testing.expectEqual(ToolKind.exec_command, tool.kind);
    try std.testing.expectEqual(ToolLifecycleStatus.failed, tool.lifecycle_status);
    try std.testing.expectEqualStrings("printf hi", tool.command_text.?);
    try std.testing.expectEqualStrings("failure", tool.output_text.?);
    try std.testing.expectEqual(@as(?i64, 1), tool.turn_index);
    try std.testing.expectEqual(@as(?i64, 5), tool.declared_line);
    try std.testing.expectEqual(@as(?i64, 6), tool.finalized_line);
    try std.testing.expectEqual(@as(?i64, 12), tool.duration_ms);
    try std.testing.expectEqual(@as(usize, 14), trace.occurrences.items.len);
    try std.testing.expectEqual(@as(?i64, 1), trace.occurrences.items[9].turn_index);
    try std.testing.expectEqualStrings("original answer", trace.occurrences.items[6].text.?);
    try std.testing.expectEqualStrings("future_entry", trace.occurrences.items[12].entry_type);
    try std.testing.expectEqual(@as(usize, 0), trace.graph_edges.items.len);
    try std.testing.expect(trace.session.parent_session_id == null);
    try std.testing.expectEqual(@as(usize, 0), trace.warnings.items.len);
}

test "Pi sibling replies branch without creating a second user turn" {
    const allocator = std.testing.allocator;
    const linear =
        \\{"type":"session","version":3,"id":"pi"}
        \\{"type":"message","id":"u","parentId":null,"message":{"role":"user","content":"ask"}}
        \\{"type":"message","id":"a1","parentId":"u","message":{"role":"assistant","content":"one"}}
        \\
    ;
    const sibling =
        \\{"type":"message","id":"a2","parentId":"u","message":{"role":"assistant","content":"two"}}
    ;
    for ([_][]const u8{ linear, linear ++ sibling }, 0..) |raw, i| {
        var full = try parseSessionTraceBytes(std.testing.io, allocator, "pi.jsonl", raw, 0, .{});
        defer full.deinit(allocator);
        var summary = try piTestSummary(allocator, raw, .{});
        defer summary.deinit(allocator);
        try std.testing.expectEqual(i == 1, full.session.has_non_linear_branches);
        try std.testing.expectEqual(i == 1, summary.session.has_non_linear_branches);
        try std.testing.expectEqual(1, full.turns.items.len);
        try std.testing.expectEqual(true, full.turns.items[0].is_active_branch);
    }
}

test "Pi thinking is private while public payloads keep envelope identity and exact raw is opt in" {
    const allocator = std.testing.allocator;
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "pi.jsonl",
        pi_test_trace,
        0,
        .{ .include_raw = true },
    );
    defer trace.deinit(allocator);
    const occurrence = trace.occurrences.items[4];
    try std.testing.expectEqualStrings("Inspecting", occurrence.text.?);
    try std.testing.expect(occurrence.message_visible and !occurrence.private);
    try std.testing.expect(std.mem.indexOf(u8, occurrence.payload_json.?, "PRIVATE_") == null);
    try std.testing.expect(std.mem.indexOf(u8, occurrence.raw_json.?, "PRIVATE_THOUGHT") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        occurrence.raw_json.?,
        "PRIVATE_PI_TOOL_SIGNATURE",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        occurrence.payload_json.?,
        "\"parentId\":\"u1\"",
    ) != null);
    const parts = try messageTextPartsFromPayloadAlloc(allocator, occurrence.payload_json.?);
    defer freeMessageTextParts(allocator, parts);
    try std.testing.expectEqual(@as(usize, 1), parts.len);
    try std.testing.expectEqualStrings("Inspecting", parts[0].text);
    var raw_event = (try parseRawTraceEvent(allocator, "pi.jsonl", 5, occurrence.raw_json.?)).?;
    defer raw_event.deinit(allocator);
    try std.testing.expectEqual(TraceFormat.pi_session_jsonl, raw_event.format);
    try std.testing.expect(std.mem.indexOf(u8, raw_event.payload_json.?, "PRIVATE_") == null);
    const private_source =
        \\{"type":"session","version":3,"id":"private"}
        \\{"type":"message","id":"a1","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"PRIVATE_THOUGHT"}],"stopReason":"aborted"}}
    ;
    var private_trace = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "private.jsonl",
        private_source,
        0,
        .{},
    );
    defer private_trace.deinit(allocator);
    const private_occurrence = private_trace.occurrences.items[1];
    try std.testing.expect(private_occurrence.private and !private_occurrence.message_visible);
    try std.testing.expect(private_occurrence.payload_json == null);
    try std.testing.expect(private_occurrence.raw_json == null);
    try std.testing.expect(private_trace.turns.items[0].final_answer == null);
}

test "Pi summary and selective full parsing preserve metadata without retaining omitted bodies" {
    const allocator = std.testing.allocator;
    var full = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "pi.jsonl",
        pi_test_trace,
        0,
        .{
            .include_occurrences = false,
            .include_message_bodies = false,
            .max_tools = 0,
        },
    );
    defer full.deinit(allocator);
    var summary = try piTestSummary(allocator, pi_test_trace, .{ .include_raw = true });
    defer summary.deinit(allocator);
    try std.testing.expectEqualDeep(full.session, summary.session);
    try std.testing.expectEqual(@as(usize, 0), summary.turns.items.len);
    try std.testing.expectEqual(@as(usize, 0), summary.tools.items.len);
    try std.testing.expectEqual(@as(usize, 0), summary.occurrences.items.len);
    try std.testing.expectEqual(@as(usize, 0), full.occurrences.items.len);
    try std.testing.expectEqual(@as(usize, 0), full.tools.items.len);
    try std.testing.expectEqual(@as(i64, 1), full.turns.items[0].tool_count);
    try std.testing.expect(full.turns.items[0].user_message == null);
    try std.testing.expect(full.turns.items[0].final_answer == null);
    try std.testing.expectEqual(@as(usize, 0), full.token_events.items.len);
    var projected = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "pi.jsonl",
        pi_test_trace,
        0,
        .{ .include_occurrence_payloads = false, .include_raw = true },
    );
    defer projected.deinit(allocator);
    try std.testing.expect(projected.occurrences.items[4].payload_json == null);
    try std.testing.expect(projected.occurrences.items[4].raw_json != null);
    try std.testing.expectEqualStrings("Inspecting", projected.occurrences.items[4].text.?);
}

test "Pi explicitly rejects requested Codex cumulative token event tuples in both parse routes" {
    try std.testing.expectError(
        error.PiCumulativeTokenEventsUnavailable,
        parseSessionTraceBytes(
            std.testing.io,
            std.testing.allocator,
            "pi.jsonl",
            pi_test_trace,
            0,
            .{ .include_token_events = true },
        ),
    );
    try std.testing.expectError(
        error.PiCumulativeTokenEventsUnavailable,
        piTestSummary(std.testing.allocator, pi_test_trace, .{ .include_token_events = true }),
    );
}

test "Pi version two branch settings follow parent ancestry and session names can be cleared" {
    const source =
        \\{"type":"session","version":2,"id":"branch-settings"}
        \\{"type":"model_change","id":"m1","parentId":null,"modelId":"first","provider":"one"}
        \\{"type":"thinking_level_change","id":"h1","parentId":"m1","thinkingLevel":"high"}
        \\{"type":"message","id":"u1","parentId":"h1","message":{"role":"user","content":"first"}}
        \\{"type":"message","id":"a1","parentId":"u1","message":{"role":"assistant","content":[],"stopReason":"stop"}}
        \\{"type":"model_change","id":"m2","parentId":"a1","modelId":"second","provider":"two"}
        \\{"type":"thinking_level_change","id":"l1","parentId":"m2","thinkingLevel":"low"}
        \\{"type":"message","id":"u2","parentId":"l1","message":{"role":"user","content":"second"}}
        \\{"type":"message","id":"u3","parentId":"a1","message":{"role":"user","content":"old branch"}}
        \\{"type":"session_info","id":"n1","parentId":"u3","name":"Old name"}
        \\{"type":"session_info","id":"n2","parentId":"n1","name":"  "}
    ;
    const allocator = std.testing.allocator;
    var full = try parseSessionTraceBytes(std.testing.io, allocator, "pi.jsonl", source, 0, .{});
    defer full.deinit(allocator);
    var summary = try piTestSummary(allocator, source, .{});
    defer summary.deinit(allocator);
    try std.testing.expectEqualDeep(full.session, summary.session);
    try std.testing.expectEqualStrings("second", full.turns.items[1].model.?);
    try std.testing.expectEqualStrings("low", full.turns.items[1].reasoning_effort.?);
    try std.testing.expectEqualStrings("first", full.turns.items[2].model.?);
    try std.testing.expectEqualStrings("high", full.turns.items[2].reasoning_effort.?);
    try std.testing.expectEqualStrings("first", full.session.model.?);
    try std.testing.expectEqualStrings("one", full.session.model_provider.?);
    try std.testing.expect(full.session.thread_name == null);
    try std.testing.expectEqualStrings("pi_inactive_branch", full.turns.items[1].status_reason.?);
    const missing_name_source = source ++
        "\n{\"type\":\"session_info\",\"id\":\"n3\",\"parentId\":\"n2\",\"name\":\"Named\"}\n" ++
        "{\"type\":\"session_info\",\"id\":\"n4\",\"parentId\":\"n3\"}";
    var cleared = try piTestSummary(allocator, missing_name_source, .{});
    defer cleared.deinit(allocator);
    try std.testing.expect(cleared.session.thread_name == null);
}

test "Pi legacy linear sessions tolerate malformed tails and retain unknown entries" {
    const source =
        \\{"type":"session","id":"legacy","timestamp":"2025-01-01T00:00:00Z"}
        \\{"type":"message","message":{"role":"user","content":"first"}}
        \\{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"interrupted"}],"stopReason":"aborted","errorMessage":"cancelled"}}
        \\{"type":"message","message":{"role":"user","content":"second"}}
        \\{"type":"message","message":{"role":"assistant","content":[],"stopReason":"error","errorMessage":"failed"}}
        \\{"type":"message","message":{"role":"hookMessage","content":"legacy custom"}}
        \\{"type":"future_entry","opaque":"kept"}
        \\{"type":"message"
    ;
    const allocator = std.testing.allocator;
    var full = try parseSessionTraceBytes(std.testing.io, allocator, "pi.jsonl", source, 0, .{});
    defer full.deinit(allocator);
    var summary = try piTestSummary(allocator, source, .{});
    defer summary.deinit(allocator);
    try std.testing.expectEqualDeep(full.session, summary.session);
    try std.testing.expectEqual(@as(usize, 2), full.turns.items.len);
    try std.testing.expectEqual(TurnStatus.aborted, full.turns.items[0].status);
    try std.testing.expectEqual(TurnStatus.@"error", full.turns.items[1].status);
    try std.testing.expectEqualStrings("cancelled", full.turns.items[0].aborted_reason.?);
    try std.testing.expectEqualStrings("failed", full.turns.items[1].@"error".?);
    try std.testing.expectEqual(@as(usize, 1), full.warnings.items.len);
    try std.testing.expectEqual(@as(usize, 7), full.occurrences.items.len);
    try std.testing.expectEqual(@as(?i64, 2), full.occurrences.items[6].turn_index);
    try std.testing.expectEqual(@as(?i64, null), full.session.total_tokens);
}

test "Pi requires a validated first header and never synthesizes absent usage counters" {
    const invalid_header =
        \\{"type":"session","id":123}
        \\{"type":"session","version":3,"id":"later"}
    ;
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnclassifiedSessionFormat, parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "pi.jsonl",
        invalid_header,
        0,
        .{},
    ));
    const source =
        \\{"type":"session","version":3,"id":"partial-usage"}
        \\{"type":"message","id":"u1","parentId":null,"message":{"role":"user","content":"question"}}
        \\{"type":"message","id":"a1","parentId":"u1","message":{"role":"assistant","content":[],"usage":{"input":2,"output":3,"cacheRead":0,"cacheWrite":0},"stopReason":"stop"}}
        \\{"type":"message","id":"a2","parentId":"u1","message":{"role":"assistant","content":[],"usage":{"input":-1,"output":"bad","cacheRead":0,"cacheWrite":0,"totalTokens":5},"stopReason":"stop"}}
    ;
    var partial = try parseSessionTraceBytes(std.testing.io, allocator, "pi.jsonl", source, 0, .{});
    defer partial.deinit(allocator);
    try std.testing.expectEqual(@as(?i64, null), partial.turns.items[0].reasoning_output_tokens);
    try std.testing.expectEqual(@as(?i64, 5), partial.session.total_tokens);
    try std.testing.expectEqual(@as(?i64, 2), partial.session.input_tokens);
    try std.testing.expectEqual(@as(?i64, 3), partial.session.output_tokens);
    try std.testing.expectEqual(@as(usize, 2), partial.warnings.items.len);
    var parsed_usage = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        "{\"input\":1}",
        .{},
    );
    defer parsed_usage.deinit();
    const absent_total = PiUsage.read(valueObject(parsed_usage.value).?);
    try std.testing.expect(absent_total.total_tokens == null);
    try std.testing.expect(absent_total.input_tokens == null);
}

test "Pi usage preserves provider totals while rejecting fractional and overflowing input" {
    const cases = [_]struct { json: []const u8, valid: bool, input: ?i64, total: ?i64 }{
        .{
            .json =
            \\{"input":1,"cacheRead":2,"cacheWrite":3,"output":4,"totalTokens":99}
            ,
            .valid = true,
            .input = 6,
            .total = 99,
        },
        .{
            .json =
            \\{"input":1.5,"cacheRead":0,"cacheWrite":0,"output":4,"totalTokens":5}
            ,
            .valid = false,
            .input = null,
            .total = 5,
        },
        .{
            .json =
            \\{"input":9223372036854775807,"cacheRead":1,"cacheWrite":0,"output":0,"totalTokens":9223372036854775807}
            ,
            .valid = false,
            .input = null,
            .total = std.math.maxInt(i64),
        },
        .{
            .json =
            \\{"input":1,"cacheRead":0,"cacheWrite":0,"output":4,"reasoning":5,"totalTokens":5}
            ,
            .valid = false,
            .input = 1,
            .total = 5,
        },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            case.json,
            .{},
        );
        defer parsed.deinit();
        const usage = PiUsage.read(valueObject(parsed.value).?);
        try std.testing.expectEqual(case.valid, usage.valid);
        try std.testing.expectEqual(case.input, usage.input_tokens);
        try std.testing.expectEqual(case.total, usage.total_tokens);
    }
}

const PiVisitorProbe = struct {
    source: []const u8,
    offset: usize = 0,
    lines: usize = 0,

    fn visit(self: *PiVisitorProbe, bytes: []const u8, line_number: usize) !void {
        const next = std.mem.indexOfScalarPos(u8, self.source, self.offset, '\n');
        const end = next orelse self.source.len;
        try std.testing.expectEqualStrings(self.source[self.offset..end], bytes);
        self.lines += 1;
        try std.testing.expectEqual(self.lines, line_number);
        self.offset = if (next != null) end + 1 else end;
    }
};

test "Pi full and summary visitors preserve physical bytes and streaming metrics" {
    const header_end = comptime std.mem.indexOfScalar(u8, pi_test_trace, '\n').? + 1;
    const source = pi_test_trace[0..header_end] ++ " \r\n" ++ pi_test_trace[header_end..];
    const allocator = std.testing.allocator;
    var full_reader = std.Io.Reader.fixed(source);
    var summary_reader = std.Io.Reader.fixed(source);
    var full_probe = PiVisitorProbe{ .source = source };
    var summary_probe = PiVisitorProbe{ .source = source };
    var full_metrics = StreamMetrics{};
    var summary_metrics = StreamMetrics{};
    var full = try parseSessionTraceReaderWithVisitorMetrics(
        std.testing.io,
        allocator,
        "pi.jsonl",
        &full_reader,
        0,
        .{},
        &full_probe,
        PiVisitorProbe.visit,
        &full_metrics,
    );
    defer full.deinit(allocator);
    var summary = try parseSessionSummaryTraceReaderWithVisitorMetrics(
        std.testing.io,
        allocator,
        "pi.jsonl",
        &summary_reader,
        0,
        .{},
        &summary_probe,
        PiVisitorProbe.visit,
        &summary_metrics,
    );
    defer summary.deinit(allocator);
    try std.testing.expectEqual(TraceFormat.pi_session_jsonl, full.session.source_format);
    try std.testing.expectEqual(TraceFormat.pi_session_jsonl, summary.session.source_format);
    try std.testing.expectEqualDeep(full_metrics, summary_metrics);
    try std.testing.expectEqual(@as(usize, source.len), full_metrics.bytes_read);
    try std.testing.expectEqual(@as(usize, 15), full_metrics.lines_seen);
    try std.testing.expectEqual(@as(usize, source.len), full_probe.offset);
    try std.testing.expectEqual(@as(usize, source.len), summary_probe.offset);
    try std.testing.expectEqual(@as(usize, 1), full.occurrences.items[0].line_number);
    try std.testing.expectEqual(@as(usize, 0), full.occurrences.items[0].ordinal);
    const expected_id = computeSourceEventId("pi.jsonl", 6, 4);
    try std.testing.expectEqualStrings(&expected_id, full.occurrences.items[4].sourceEventId());
}

test "Pi full and summary ownership survives every allocation failure" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        checkPiTraceAllocation,
        .{},
    );
}

fn checkPiTraceAllocation(allocator: std.mem.Allocator) !void {
    var full = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "pi.jsonl",
        pi_test_trace,
        0,
        .{ .include_raw = true },
    );
    defer full.deinit(allocator);
    var summary = try piTestSummary(allocator, pi_test_trace, .{});
    defer summary.deinit(allocator);
    try std.testing.expectEqualDeep(full.session, summary.session);
    try std.testing.expectEqual(@as(usize, 2), full.turns.items.len);
}

test "parseRawTraceEvent detects newer event_msg" {
    const line =
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-04-01T00:00:00Z\"," ++
        "\"payload\":{\"type\":\"task_started\",\"turn_id\":\"t1\"}}";
    var event = (try parseRawTraceEvent(std.testing.allocator, "rollout.jsonl", 1, line)).?;
    defer event.deinit(std.testing.allocator);
    try std.testing.expectEqual(TraceFormat.new_044_plus, event.format);
    try std.testing.expectEqualStrings("event_msg", event.entry_type);
    try std.testing.expectEqualStrings("task_started", event.event_type.?);
}

test "canonical messages normalize and suppress repeated source carriers" {
    const source =
        "{\"type\":\"session_meta\"," ++
        "\"timestamp\":\"2026-07-13T00:00:00Z\"," ++
        "\"payload\":{\"id\":\"messages\"}}\n" ++
        "{\"type\":\"response_item\"," ++
        "\"timestamp\":\"2026-07-13T00:00:01Z\"," ++
        "\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"input_text\"," ++
        "\"text\":\"# AGENTS.md instructions for /repo\"}]}}\n" ++
        "{\"type\":\"response_item\"," ++
        "\"timestamp\":\"2026-07-13T00:00:02Z\"," ++
        "\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[" ++
        "{\"type\":\"output_text\"," ++
        "\"text\":\"Echo: prior\\n\\nAnswer\\r\\n\"}]}}\n" ++
        "{\"type\":\"event_msg\"," ++
        "\"timestamp\":\"2026-07-13T00:00:02Z\"," ++
        "\"payload\":{\"type\":\"agent_message\",\"message\":\"Answer\"}}\n" ++
        "{\"type\":\"response_item\"," ++
        "\"timestamp\":\"2026-07-13T00:00:03Z\"," ++
        "\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"input_text\",\"text\":\"Hello\\r\\n\"}]}}\n" ++
        "{\"type\":\"event_msg\"," ++
        "\"timestamp\":\"2026-07-13T00:00:03Z\"," ++
        "\"payload\":{\"type\":\"user_message\",\"message\":\"Hello\"}}\n";
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "/tmp/messages.jsonl",
        source,
        nowRealtimeNs(std.testing.io),
        .{},
    );
    defer trace.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 6), trace.occurrences.items.len);
    try std.testing.expect(!trace.occurrences.items[1].message_visible);
    try std.testing.expect(trace.occurrences.items[2].message_visible);
    try std.testing.expectEqualStrings(
        "Answer",
        trace.occurrences.items[2].text.?,
    );
    try std.testing.expectEqualStrings(
        "2026-07-13T00:00:02+00:00",
        trace.occurrences.items[2].timestamp.?,
    );
    try std.testing.expect(!trace.occurrences.items[3].message_visible);
    try std.testing.expect(trace.occurrences.items[4].message_visible);
    try std.testing.expectEqualStrings(
        "Hello",
        trace.occurrences.items[4].text.?,
    );
    try std.testing.expect(!trace.occurrences.items[5].message_visible);
}

test "canonical messages preserve identical text across turns" {
    const source =
        "{\"type\":\"session_meta\",\"timestamp\":\"2026-07-13T00:00:00Z\"," ++
        "\"payload\":{\"id\":\"repeated-messages\"}}\n" ++
        "{\"type\":\"response_item\",\"timestamp\":\"2026-07-13T00:00:02Z\"," ++
        "\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"input_text\",\"text\":\"yes\"}]}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-07-13T00:00:02Z\"," ++
        "\"payload\":{\"type\":\"user_message\",\"message\":\"yes\"}}\n" ++
        "{\"type\":\"response_item\",\"timestamp\":\"2026-07-13T00:01:02Z\"," ++
        "\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"input_text\",\"text\":\"yes\"}]}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-07-13T00:01:02Z\"," ++
        "\"payload\":{\"type\":\"user_message\",\"message\":\"yes\"}}\n";
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "/tmp/repeated-messages.jsonl",
        source,
        nowRealtimeNs(std.testing.io),
        .{},
    );
    defer trace.deinit(std.testing.allocator);

    try std.testing.expect(trace.occurrences.items[1].message_visible);
    try std.testing.expect(!trace.occurrences.items[2].message_visible);
    try std.testing.expect(trace.occurrences.items[3].message_visible);
    try std.testing.expect(!trace.occurrences.items[4].message_visible);
}

test "parseRawTraceEvent skips state and malformed lines" {
    try std.testing.expect((try parseRawTraceEvent(std.testing.allocator, "x", 1, "")) == null);
    try std.testing.expect((try parseRawTraceEvent(
        std.testing.allocator,
        "x",
        2,
        "{\"record_type\":\"state\"}",
    )) == null);
    try std.testing.expect((try parseRawTraceEvent(std.testing.allocator, "x", 3, "{bad")) == null);
}

test "parseRawTraceEvent detects old root function call output" {
    const line =
        "{\"call_id\":\"call-1\",\"output\":\"ok\",\"timestamp\":\"2025-08-01T00:00:00Z\"}";
    var event = (try parseRawTraceEvent(std.testing.allocator, "old.jsonl", 4, line)).?;
    defer event.deinit(std.testing.allocator);
    try std.testing.expectEqual(TraceFormat.old_2025_08_root_meta, event.format);
    try std.testing.expectEqualStrings("function_call_output", event.entry_type);
}

fn testPath(allocator: std.mem.Allocator, relative: []const u8) ![]u8 {
    const cwd = try std.process.currentPathAlloc(
        std.testing.io,
        allocator,
    );
    defer allocator.free(cwd);
    return std.fs.path.join(allocator, &.{ cwd, relative });
}

test "trace file entry points use the supplied directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "session.jsonl",
        .data = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"supplied-dir\"}}\n",
    });
    inline for (.{ parseSessionTrace, parseSessionSummaryTrace }) |parse| {
        var trace = try parse(std.testing.io, tmp.dir, std.testing.allocator, "session.jsonl", .{});
        defer trace.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("supplied-dir", trace.session.session_id.?);
        try std.testing.expectEqualStrings("session.jsonl", trace.session.path);
    }
}

test "trace ongoing status uses the supplied clock at the threshold" {
    const FixedClock = struct {
        fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .real);
            return .{ .nanoseconds = 120 * std.time.ns_per_s };
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = FixedClock.now;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const content = "{\"type\":\"event_msg\",\"payload\":" ++
        "{\"type\":\"task_started\",\"turn_id\":\"open\"}}\n";
    inline for (.{ parseSessionTraceReader, parseSessionSummaryTraceReader }) |parse| {
        for ([_]i128{ 60, 59 }) |modified_seconds| {
            var reader: std.Io.Reader = .fixed(content);
            var trace = try parse(
                io,
                std.testing.allocator,
                "session.jsonl",
                &reader,
                modified_seconds * std.time.ns_per_s,
                .{},
            );
            defer trace.deinit(std.testing.allocator);
            try std.testing.expectEqual(modified_seconds == 60, trace.session.is_ongoing);
            try std.testing.expectEqualStrings(
                if (modified_seconds == 60) "fresh_ongoing_turn" else "stale_ongoing_file",
                trace.session.status_reason.?,
            );
        }
    }
}

test "one observation instant controls full summary and Pi freshness" {
    const codex = "{\"type\":\"event_msg\",\"payload\":" ++
        "{\"type\":\"task_started\",\"turn_id\":\"open\"}}\n";
    const pi =
        \\{"type":"session","version":3,"id":"pi-open","timestamp":"2026-07-26T10:00:00Z","cwd":"/repo"}
        \\{"type":"message","id":"user-1","parentId":null,"timestamp":"2026-07-26T10:00:01Z","message":{"role":"user","content":[{"type":"text","text":"continue"}]}}
    ;
    inline for (.{ parseSessionTraceReader, parseSessionSummaryTraceReader }) |parse| {
        for ([_][]const u8{ codex, pi }) |source| {
            for ([_]i128{ 120, 121 }) |as_of_seconds| {
                var reader: std.Io.Reader = .fixed(source);
                var trace = try parse(
                    std.testing.io,
                    std.testing.allocator,
                    "session.jsonl",
                    &reader,
                    60 * std.time.ns_per_s,
                    .{ .as_of_ns = as_of_seconds * std.time.ns_per_s },
                );
                defer trace.deinit(std.testing.allocator);
                try std.testing.expectEqual(as_of_seconds == 120, trace.session.is_ongoing);
            }
        }
    }
}

test "parseSessionTrace reconstructs new complete turn" {
    const path = try testPath(
        std.testing.allocator,
        "libs/trace_core/testdata/new_044_plus.jsonl",
    );
    defer std.testing.allocator.free(path);
    var trace = try parseSessionTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        path,
        .{
            .ongoing_threshold_secs = 0,
            .include_token_events = true,
        },
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("new-session", trace.session.session_id.?);
    try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
    try std.testing.expectEqual(TurnStatus.complete, trace.turns.items[0].status);
    try std.testing.expectEqual(@as(i64, 15), trace.turns.items[0].total_tokens.?);
    try std.testing.expect(trace.turns.items[0].has_compaction);
    try std.testing.expectEqual(@as(usize, 1), trace.tools.items.len);
    try std.testing.expectEqual(ToolKind.exec_command, trace.tools.items[0].kind);
    try std.testing.expectEqual(@as(usize, 1), trace.token_events.items.len);
    try std.testing.expectEqual(
        @as(i64, 1),
        trace.token_events.items[0].turn_index,
    );
    try std.testing.expectEqual(
        @as(i64, 15),
        trace.token_events.items[0].total_tokens.?,
    );
    try std.testing.expectEqualStrings(
        "sha256:",
        trace.occurrences
            .items[trace.token_events.items[0].occurrence_index]
            .sourceEventId()[0..7],
    );
}

test "lossless token events retain lineage, both usage tuples, and event settings" {
    const source =
        \\{"type":"session_meta","timestamp":"2026-07-13T00:00:00Z","payload":{"id":"worker","session_id":"root","parent_thread_id":"parent","model":"gpt-before"}}
        \\{"type":"event_msg","timestamp":"2026-07-13T00:00:01Z","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-after","service_tier":"priority"}}}
        \\{"type":"event_msg","ordinal":41,"timestamp":"2026-07-13T00:00:02Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20,"cached_input_tokens":8,"output_tokens":3,"reasoning_output_tokens":1,"total_tokens":23},"last_token_usage":{"input_tokens":7,"cached_input_tokens":4,"output_tokens":2,"reasoning_output_tokens":1,"total_tokens":9}}}}
        \\
    ;
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "/provenance/worker.jsonl",
        source,
        nowRealtimeNs(std.testing.io),
        .{
            .include_token_events = true,
            .include_occurrence_payloads = false,
        },
    );
    defer trace.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("worker", trace.session.session_id.?);
    try std.testing.expectEqualStrings("root", trace.session.root_session_id.?);
    try std.testing.expectEqualStrings("parent", trace.session.parent_session_id.?);
    try std.testing.expectEqualStrings("parent_thread_id", trace.session.parent_relation.?);
    try std.testing.expect(!trace.session.lineage_conflict);
    try std.testing.expectEqual(@as(usize, 1), trace.token_events.items.len);
    const event = trace.token_events.items[0];
    try std.testing.expectEqual(@as(?u64, 41), event.persisted_ordinal);
    try std.testing.expectEqual(@as(usize, 2), event.occurrence_index);
    const occurrence = trace.occurrences.items[event.occurrence_index];
    try std.testing.expect(occurrence.payload_json == null);
    try std.testing.expect(occurrence.timestamp != null);
    try std.testing.expect(event.has_total_usage);
    try std.testing.expect(event.has_last_usage);
    try std.testing.expectEqual(@as(i64, 20), event.total_input_tokens.?);
    try std.testing.expectEqual(@as(i64, 7), event.last_input_tokens.?);
    try std.testing.expectEqualStrings("gpt-after", event.model.?);
    try std.testing.expectEqualStrings("priority", event.service_tier.?);
}

/// A snapshot before the first record, two records (the second is a compaction
/// request), a repeated snapshot, and the zero-usage marker after compaction.
const codex_usage_record_trace =
    \\{"type":"session_meta","timestamp":"2026-11-28T00:00:00Z","payload":{"id":"thread-a","session_id":"root-a","model":"gpt-x"}}
    \\{"type":"event_msg","timestamp":"2026-11-28T00:00:01Z","payload":{"type":"task_started","turn_id":"turn-1"}}
    \\{"type":"event_msg","ordinal":2,"timestamp":"2026-11-28T00:00:02Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12},"last_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}}
    \\{"type":"token_usage_record","ordinal":3,"timestamp":"2026-11-28T00:00:03Z","payload":{"thread_id":"thread-a","turn_id":"turn-1","session_id":"root-a","response_id":"resp-1","usage":{"input_tokens":40,"cached_input_tokens":30,"cache_write_input_tokens":5,"output_tokens":7,"reasoning_output_tokens":3,"total_tokens":47}}}
    \\{"type":"event_msg","ordinal":4,"timestamp":"2026-11-28T00:00:04Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50,"cached_input_tokens":30,"output_tokens":9,"reasoning_output_tokens":3,"total_tokens":59},"last_token_usage":{"input_tokens":40,"cached_input_tokens":30,"output_tokens":7,"reasoning_output_tokens":3,"total_tokens":47}}}}
    \\{"type":"event_msg","ordinal":5,"timestamp":"2026-11-28T00:00:05Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50,"cached_input_tokens":30,"output_tokens":9,"reasoning_output_tokens":3,"total_tokens":59},"last_token_usage":{"input_tokens":40,"cached_input_tokens":30,"output_tokens":7,"reasoning_output_tokens":3,"total_tokens":47}}}}
    \\{"type":"token_usage_record","ordinal":6,"timestamp":"2026-11-28T00:00:06Z","payload":{"thread_id":"thread-a","turn_id":"turn-1","session_id":"root-a","response_id":"resp-compact","usage":{"input_tokens":60,"cached_input_tokens":50,"cache_write_input_tokens":0,"output_tokens":8,"reasoning_output_tokens":0,"total_tokens":68}}}
    \\{"type":"compacted","ordinal":7,"timestamp":"2026-11-28T00:00:06Z","payload":{"message":""}}
    \\{"type":"event_msg","ordinal":8,"timestamp":"2026-11-28T00:00:06Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50,"cached_input_tokens":30,"output_tokens":9,"reasoning_output_tokens":3,"total_tokens":59},"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":11}}}}
    \\{"type":"event_msg","timestamp":"2026-11-28T00:00:07Z","payload":{"type":"task_complete","turn_id":"turn-1"}}
    \\
;

fn parseCodexUsage(
    allocator: std.mem.Allocator,
    source: []const u8,
    include_token_events: bool,
) !CanonicalSessionTrace {
    return parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "/codex/usage.jsonl",
        source,
        0,
        .{ .include_token_events = include_token_events, .include_raw = true },
    );
}

test "Codex usage records emit per-request rows and supersede covered snapshots" {
    var trace = try parseCodexUsage(std.testing.allocator, codex_usage_record_trace, true);
    defer trace.deinit(std.testing.allocator);
    const events = trace.token_events.items;
    try std.testing.expectEqual(@as(usize, 3), events.len);
    try std.testing.expect(events[0].usage_model == null);
    try std.testing.expect(events[0].has_total_usage);
    try std.testing.expectEqual(@as(?i64, 12), events[0].total_total_tokens);
    try std.testing.expectEqual(@as(?u64, 2), events[0].persisted_ordinal);

    const request = events[1];
    try std.testing.expectEqualStrings("per-request", request.usage_model.?);
    try std.testing.expectEqualStrings("thread-a:resp-1", request.request_key.?);
    try std.testing.expectEqualStrings("here", request.request_record.?);
    try std.testing.expectEqualStrings("final", request.usage_finality.?);
    try std.testing.expectEqualStrings("usable", request.quantity_state.?);
    try std.testing.expect(request.has_last_usage and !request.has_total_usage);
    try std.testing.expectEqual(@as(?u64, 3), request.persisted_ordinal);
    try std.testing.expectEqual(@as(?i64, 1), request.turn_index);
    try std.testing.expectEqualStrings("gpt-x", request.model.?);
    const counters = [_]?i64{
        request.input_tokens,       request.cached_input_tokens,
        request.output_tokens,      request.reasoning_output_tokens,
        request.total_tokens,       request.cache_creation_input_tokens,
        request.last_input_tokens,  request.last_cached_input_tokens,
        request.last_output_tokens, request.last_reasoning_output_tokens,
        request.last_total_tokens,
    };
    const expected = [_]?i64{ 40, 30, 7, 3, 47, 5, 40, 30, 7, 3, 47 };
    try std.testing.expectEqualSlices(?i64, &expected, &counters);
    try std.testing.expect(request.total_input_tokens == null);
    try std.testing.expect(request.total_total_tokens == null);
    const occurrence = trace.occurrences.items[request.occurrence_index];
    try std.testing.expectEqualStrings("token_usage_record", occurrence.entry_type);
    try std.testing.expectEqual(@as(?i64, 1), occurrence.turn_index);

    // The compaction request is usage that no snapshot reports.
    try std.testing.expectEqualStrings("thread-a:resp-compact", events[2].request_key.?);
    try std.testing.expectEqual(@as(?i64, 68), events[2].total_tokens);
    try std.testing.expectEqual(@as(?u64, 6), events[2].persisted_ordinal);
}

test "Codex usage records leave turn and session counters to token_count" {
    for ([_]bool{ true, false }) |include_token_events| {
        var trace = try parseCodexUsage(
            std.testing.allocator,
            codex_usage_record_trace,
            include_token_events,
        );
        defer trace.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
        const turn = trace.turns.items[0];
        try std.testing.expectEqual(TurnStatus.complete, turn.status);
        try std.testing.expect(turn.has_compaction);
        try std.testing.expectEqual(@as(?i64, 59), turn.total_tokens);
        try std.testing.expectEqual(@as(?i64, 50), turn.input_tokens);
        try std.testing.expectEqual(@as(?i64, 59), trace.session.total_tokens);
        try std.testing.expectEqual(@as(i64, 4), trace.session.token_usage_observation_count);
        const rows: usize = if (include_token_events) 3 else 0;
        try std.testing.expectEqual(rows, trace.token_events.items.len);
    }
}

/// Ordinal 3 precedes the record that covers it. Ordinal 6 is covered and 7
/// repeats it. Ordinal 8 is usage no record covers (an older writer continuing
/// the rollout) and 9 repeats it. Ordinal 11 is the compaction marker.
const codex_coverage_trace =
    \\{"type":"session_meta","payload":{"id":"s"}}
    \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}
    \\{"type":"event_msg","ordinal":3,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12},"last_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}}
    \\{"type":"token_usage_record","ordinal":4,"payload":{"thread_id":"s","turn_id":"t1","response_id":"a","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}
    \\{"type":"token_usage_record","ordinal":5,"payload":{"thread_id":"s","turn_id":"t1","response_id":"b","usage":{"input_tokens":20,"cached_input_tokens":5,"output_tokens":3,"reasoning_output_tokens":1,"total_tokens":23}}}
    \\{"type":"event_msg","ordinal":6,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30,"cached_input_tokens":5,"output_tokens":5,"reasoning_output_tokens":1,"total_tokens":35},"last_token_usage":{"input_tokens":20,"cached_input_tokens":5,"output_tokens":3,"reasoning_output_tokens":1,"total_tokens":23}}}}
    \\{"type":"event_msg","ordinal":7,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30,"cached_input_tokens":5,"output_tokens":5,"reasoning_output_tokens":1,"total_tokens":35},"last_token_usage":{"input_tokens":20,"cached_input_tokens":5,"output_tokens":3,"reasoning_output_tokens":1,"total_tokens":23}}}}
    \\{"type":"event_msg","ordinal":8,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":45,"cached_input_tokens":5,"output_tokens":9,"reasoning_output_tokens":1,"total_tokens":54},"last_token_usage":{"input_tokens":15,"cached_input_tokens":0,"output_tokens":4,"reasoning_output_tokens":0,"total_tokens":19}}}}
    \\{"type":"event_msg","ordinal":9,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":45,"cached_input_tokens":5,"output_tokens":9,"reasoning_output_tokens":1,"total_tokens":54},"last_token_usage":{"input_tokens":15,"cached_input_tokens":0,"output_tokens":4,"reasoning_output_tokens":0,"total_tokens":19}}}}
    \\{"type":"compacted","ordinal":10,"payload":{"message":""}}
    \\{"type":"event_msg","ordinal":11,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":45,"cached_input_tokens":5,"output_tokens":9,"reasoning_output_tokens":1,"total_tokens":54},"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":7}}}}
    \\
;

/// The same snapshots without records: Seq 1.7.0 keeps every row, markers too.
const codex_no_record_trace =
    \\{"type":"session_meta","payload":{"id":"s"}}
    \\{"type":"event_msg","ordinal":2,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20,"cached_input_tokens":5,"output_tokens":3,"reasoning_output_tokens":1,"total_tokens":23},"last_token_usage":{"input_tokens":20,"cached_input_tokens":5,"output_tokens":3,"reasoning_output_tokens":1,"total_tokens":23}}}}
    \\{"type":"event_msg","ordinal":3,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20,"cached_input_tokens":5,"output_tokens":3,"reasoning_output_tokens":1,"total_tokens":23},"last_token_usage":{"input_tokens":20,"cached_input_tokens":5,"output_tokens":3,"reasoning_output_tokens":1,"total_tokens":23}}}}
    \\{"type":"compacted","ordinal":4,"payload":{"message":""}}
    \\{"type":"event_msg","ordinal":5,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20,"cached_input_tokens":5,"output_tokens":3,"reasoning_output_tokens":1,"total_tokens":23},"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":7}}}}
    \\
;

/// Two records with identical usage.
const codex_identical_records =
    \\{"type":"session_meta","payload":{"id":"s"}}
    \\{"type":"token_usage_record","ordinal":2,"payload":{"thread_id":"s","response_id":"one","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}
    \\{"type":"token_usage_record","ordinal":3,"payload":{"thread_id":"s","response_id":"two","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}
    \\
;

/// Snapshots reporting that usage after one, two and three responses.
const codex_identical_first_snapshot =
    \\{"type":"event_msg","ordinal":4,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12},"last_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}}
    \\
;
const codex_identical_first_repeat =
    \\{"type":"event_msg","ordinal":9,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12},"last_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}}
    \\
;
const codex_identical_second_snapshot =
    \\{"type":"event_msg","ordinal":5,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20,"cached_input_tokens":0,"output_tokens":4,"reasoning_output_tokens":0,"total_tokens":24},"last_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}}
    \\
;
const codex_surplus_snapshot_line =
    \\{"type":"event_msg","ordinal":6,"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30,"cached_input_tokens":0,"output_tokens":6,"reasoning_output_tokens":0,"total_tokens":36},"last_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}}
    \\
;

fn expectTokenOrdinals(source: []const u8, expected: []const u64) !void {
    var trace = try parseCodexUsage(std.testing.allocator, source, true);
    defer trace.deinit(std.testing.allocator);
    var ordinals: [16]u64 = undefined;
    const events = trace.token_events.items;
    try std.testing.expect(events.len <= ordinals.len);
    for (events, ordinals[0..events.len]) |event, *ordinal| {
        ordinal.* = event.persisted_ordinal orelse return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualSlices(u64, expected, ordinals[0..events.len]);
}

test "Codex snapshots are dropped by record coverage, not by position" {
    // 3 and 6 are covered, 7 repeats a dropped snapshot, 11 is a marker; the
    // uncovered continuation 8 and its repeat 9 remain cumulative rows.
    try expectTokenOrdinals(codex_coverage_trace, &.{ 4, 5, 8, 9 });
    // Without records every snapshot remains, including the marker.
    try expectTokenOrdinals(codex_no_record_trace, &.{ 2, 3, 5 });
}

test "Codex snapshot coverage consumes one record per snapshot" {
    const records = codex_identical_records;
    const first = codex_identical_first_snapshot;
    const second = codex_identical_second_snapshot;
    try expectTokenOrdinals(records ++ first ++ second, &.{ 2, 3 });
    // Two records cover two of three snapshots of the same usage.
    try expectTokenOrdinals(records ++ first ++ second ++ codex_surplus_snapshot_line, &.{
        2, 3, 6,
    });
    // A repeat of a dropped snapshot consumes no record, so the next snapshot
    // still finds the second record.
    try expectTokenOrdinals(records ++ first ++ codex_identical_first_repeat ++ second, &.{
        2, 3,
    });
}

/// One token_count line; usage tuples are (input, cached, output, reasoning, total).
fn snapshotLine(comptime ordinal: u32, comptime total: [5]u32, comptime last: [5]u32) []const u8 {
    return std.fmt.comptimePrint(
        "{{\"type\":\"event_msg\",\"ordinal\":{d},\"payload\":{{\"type\":\"token_count\"," ++
            "\"info\":{{\"total_token_usage\":{s},\"last_token_usage\":{s}}}}}}}\n",
        .{ ordinal, comptime usageJson(total), comptime usageJson(last) },
    );
}

fn recordLine(comptime ordinal: u32, comptime usage: [5]u32) []const u8 {
    return std.fmt.comptimePrint(
        "{{\"type\":\"token_usage_record\",\"ordinal\":{d},\"payload\":{{\"thread_id\":\"s\"," ++
            "\"response_id\":\"r{d}\",\"usage\":{s}}}}}\n",
        .{ ordinal, ordinal, comptime usageJson(usage) },
    );
}

fn usageJson(comptime usage: [5]u32) []const u8 {
    return std.fmt.comptimePrint(
        "{{\"input_tokens\":{d},\"cached_input_tokens\":{d},\"output_tokens\":{d}," ++
            "\"reasoning_output_tokens\":{d},\"total_tokens\":{d}}}",
        .{ usage[0], usage[1], usage[2], usage[3], usage[4] },
    );
}

const rereport_meta = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"s\"}}\n";
/// A token_count that asserts no usage (rate limits only).
const rereport_usage_less_line =
    \\{"type":"event_msg","ordinal":4,"payload":{"type":"token_count","info":null,"rate_limits":{"primary":{"used_percent":1.5}}}}
    \\
;
const rereport_compacted_line =
    \\{"type":"compacted","ordinal":4,"payload":{"message":""}}
    \\
;
const rereport_usage = [5]u32{ 20, 5, 3, 1, 23 };
const rereport_other = [5]u32{ 15, 0, 4, 0, 19 };
const rereport_both = [5]u32{ 35, 5, 7, 1, 42 };
/// Record 2 and its own snapshot 3, which it covers.
const rereport_covered = rereport_meta ++ recordLine(2, rereport_usage) ++
    snapshotLine(3, rereport_usage, rereport_usage);
/// Re-reports of snapshot 3 at ordinals 5 and 6.
const rereport_covered_5 = snapshotLine(5, rereport_usage, rereport_usage);
const rereport_covered_6 = snapshotLine(6, rereport_usage, rereport_usage);
const rereport_marker_5 = snapshotLine(5, rereport_usage, .{ 0, 0, 0, 0, 9 });
/// An uncovered snapshot at ordinal 4 and its re-report at ordinal 6.
const rereport_uncovered_4 = snapshotLine(4, rereport_both, rereport_other);
const rereport_uncovered_6 = snapshotLine(6, rereport_both, rereport_other);

test "Codex re-report after a usage-less snapshot is still dropped" {
    // The usage-less snapshot 4 is kept; re-report 5 of covered snapshot 3 is
    // dropped, so only record 2 counts the response.
    try expectTokenOrdinals(
        rereport_covered ++ rereport_usage_less_line ++ rereport_covered_5,
        &.{ 2, 4 },
    );
}

test "Codex re-report after a compaction marker is still dropped" {
    try expectTokenOrdinals(
        rereport_covered ++ rereport_compacted_line ++ rereport_marker_5 ++ rereport_covered_6,
        &.{2},
    );
}

test "Codex re-reports after another snapshot copy their first report decision" {
    // Re-report 5 copies dropped snapshot 3; re-report 6 copies kept snapshot 4.
    try expectTokenOrdinals(
        rereport_covered ++ rereport_uncovered_4 ++ rereport_covered_5 ++ rereport_uncovered_6,
        &.{ 2, 4, 6 },
    );
}

/// Snapshot 2 is uncovered and 4 re-reports it; record 3 has its own snapshot 5.
const rereport_kept_trace = rereport_meta ++
    snapshotLine(2, rereport_other, rereport_other) ++
    recordLine(3, rereport_usage) ++
    snapshotLine(4, rereport_other, rereport_other) ++
    snapshotLine(5, rereport_both, rereport_usage);

test "Codex re-reports of a kept snapshot stay kept and consume no record" {
    // 4 stays kept like 2, and record 3 remains for its own snapshot 5.
    try expectTokenOrdinals(rereport_kept_trace, &.{ 2, 3, 4 });
}

/// One record precedes every turn; another names turn t1 while t2 is current.
const codex_record_turn_trace =
    \\{"type":"session_meta","payload":{"id":"s"}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","turn_id":"t1","response_id":"early","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
    \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}
    \\{"type":"event_msg","payload":{"type":"agent_message","message":"one"}}
    \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1"}}
    \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","turn_id":"t1","response_id":"late","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
    \\{"type":"event_msg","payload":{"type":"agent_message","message":"two"}}
    \\{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5,"cached_input_tokens":0,"output_tokens":1,"reasoning_output_tokens":0,"total_tokens":6}}}}
    \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t2"}}
    \\
;

test "Codex turn lookup preserves first matches across the indexed prefix" {
    const alloc = std.testing.allocator;
    var trace = CanonicalSessionTrace{ .session = try SessionRecord.init(alloc, "s.jsonl") };
    defer trace.deinit(alloc);
    var parser = TraceParser{
        .allocator = alloc,
        .trace = &trace,
        .options = .{},
        .seen_messages = MessageDigestMap.init(alloc),
        .tool_lookup = .{ .enabled = false },
    };
    defer parser.seen_messages.deinit();
    defer parser.turn_ids.deinit(alloc);
    defer parser.tool_lookup.deinit(alloc);
    const ids = [_][]const u8{ "first", "boundary", "tail", "boundary", "tail", "last" };
    const queries = [_][]const u8{ "first", "boundary", "tail", "last", "unknown" };
    const prefix_lengths = [_][5]usize{
        .{ 0, 0, 1, 1, 1 },
        .{ 1, 1, 1, 2, 2 },
        .{ 2, 2, 2, 2, 2 },
    };
    for (ids, 0..) |id, i| {
        const cursor = &parser.current_turn_index;
        _ = try startTurn(alloc, &trace, trace.session.path, cursor, id, null);
        for (queries, prefix_lengths[@min(i, 2)]) |query, indexed| {
            const expected: ?usize = for (ids[0 .. i + 1], 0..) |seen, index| {
                if (std.mem.eql(u8, seen, query)) break index;
            } else null;
            try std.testing.expectEqual(expected, try parser.findTurnWithLimit(query, 2));
            try std.testing.expectEqual(indexed, parser.indexed_turns);
            try std.testing.expectEqual(@as(?usize, i), cursor.*);
        }
    }
}

test "Codex turn lookup skips unsearched suffixes and hashes only short IDs" {
    const alloc = std.testing.allocator;
    var trace = CanonicalSessionTrace{ .session = try SessionRecord.init(alloc, "s.jsonl") };
    defer trace.deinit(alloc);
    var parser = TraceParser{
        .allocator = alloc,
        .trace = &trace,
        .options = .{},
        .seen_messages = MessageDigestMap.init(alloc),
        .tool_lookup = .{ .enabled = false },
    };
    defer parser.seen_messages.deinit();
    defer parser.turn_ids.deinit(alloc);
    defer parser.tool_lookup.deinit(alloc);
    const bytes: [129]u8 = @splat('x');
    const id: []const u8 = &bytes;
    const ids = [_][]const u8{ id, "first", id[0..127], id[0..128], id, "last" };
    for (ids) |key| {
        _ = try startTurn(alloc, &trace, trace.session.path, &parser.current_turn_index, key, null);
    }
    for (0..2) |_| {
        try std.testing.expectEqual(5, try parser.findTurn("last"));
        try std.testing.expectEqual(0, parser.turn_ids.count());
    }
    for (0..4) |_| {
        try std.testing.expectEqual(1, try parser.findTurn("first"));
        try std.testing.expectEqual(2, parser.indexed_turns);
        try std.testing.expectEqual(1, parser.turn_ids.count());
    }
    try std.testing.expectEqual(null, try parser.findTurn("unknown"));
    try std.testing.expectEqual(4, parser.turn_ids.count());
    for (ids, [_]usize{ 0, 1, 2, 3, 0, 5 }) |key, expected| {
        try std.testing.expectEqual(expected, try parser.findTurn(key));
    }
}

test "Codex indexing preserves the first duplicate and cleans up on allocation failure" {
    for ([_]bool{ false, true }) |occurrences| {
        try @import("test_support").checkAllAllocationFailures(
            std.testing.allocator,
            checkTurnIndexAllocation,
            .{occurrences},
        );
    }
}

fn checkTurnIndexAllocation(allocator: std.mem.Allocator, occurrences: bool) !void {
    const source =
        \\{"type":"session_meta","payload":{"id":"s"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"b"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"c"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"d"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"e"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"f"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"g"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}
        \\{"type":"event_msg","payload":{"type":"agent_message","turn_id":"x","message":"one"}}
        \\{"type":"event_msg","payload":{"type":"agent_message","turn_id":"x","message":"two"}}
        \\{"type":"event_msg","payload":{"type":"agent_message","turn_id":"x","message":"last"}}
        \\{"type":"event_msg","payload":{"type":"agent_message","turn_id":"a","message":"first"}}
    ;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "s.jsonl", source, 0, .{
        .include_occurrences = occurrences,
        .include_occurrence_payloads = false,
    });
    defer trace.deinit(allocator);
    try std.testing.expectEqual(8, trace.turns.items.len);
    try std.testing.expectEqualStrings("first", trace.turns.items[0].final_answer.?);
    try std.testing.expectEqualStrings("last", trace.turns.items[7].final_answer.?);
}

test "Codex duplicate IDs name the first turn and unknown IDs keep the cursor" {
    const source =
        \\{"type":"session_meta","payload":{"id":"s"}}
        \\{"type":"event_msg","payload":{"type":"user_message","message":"synthetic"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-1"}}
        \\{"type":"token_usage_record","payload":{"thread_id":"s","turn_id":"turn-1","response_id":"r","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
        \\{"type":"event_msg","payload":{"type":"agent_message","turn_id":"unknown","message":"second"}}
        \\{"type":"event_msg","payload":{"type":"agent_message","turn_id":"turn-1","message":"first"}}
        \\
    ;
    var trace = try parseCodexUsage(std.testing.allocator, source, true);
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqual(2, trace.turns.items.len);
    try std.testing.expectEqualStrings("first", trace.turns.items[0].final_answer.?);
    try std.testing.expectEqualStrings("second", trace.turns.items[1].final_answer.?);
    try std.testing.expectEqual(1, trace.token_events.items.len);
    try std.testing.expectEqual(@as(?i64, 1), trace.token_events.items[0].turn_index);
}

test "Codex usage records never change turn structure" {
    const bare = try withoutUsageRecords(std.testing.allocator, codex_record_turn_trace);
    defer std.testing.allocator.free(bare);
    for ([_]bool{ true, false }) |include_token_events| {
        var trace = try parseCodexUsage(
            std.testing.allocator,
            codex_record_turn_trace,
            include_token_events,
        );
        defer trace.deinit(std.testing.allocator);
        var expected = try parseCodexUsage(std.testing.allocator, bare, include_token_events);
        defer expected.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 2), expected.turns.items.len);
        try std.testing.expectEqual(expected.turns.items.len, trace.turns.items.len);
        for (expected.turns.items, trace.turns.items) |want, got| {
            try std.testing.expectEqualStrings(want.turn_id, got.turn_id);
            try std.testing.expectEqual(want.turn_index, got.turn_index);
            try std.testing.expectEqual(want.status, got.status);
            try std.testing.expectEqualStrings(want.final_answer.?, got.final_answer.?);
            try std.testing.expectEqual(want.total_tokens, got.total_tokens);
        }
        if (!include_token_events) continue;
        const events = trace.token_events.items;
        try std.testing.expectEqual(@as(usize, 3), events.len);
        try std.testing.expect(events[0].turn_index == null);
        try std.testing.expectEqual(@as(?i64, 1), events[1].turn_index);
        // The source event keeps its position in the current turn.
        const late = trace.occurrences.items[events[1].occurrence_index];
        try std.testing.expectEqual(@as(?i64, 2), late.turn_index);
    }
}

fn withoutUsageRecords(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var kept: std.ArrayList(u8) = .empty;
    errdefer kept.deinit(allocator);
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, "\"token_usage_record\"") != null) continue;
        try kept.appendSlice(allocator, line);
        try kept.append(allocator, '\n');
    }
    return kept.toOwnedSlice(allocator);
}

const codex_usage_identity_trace =
    \\{"type":"session_meta","timestamp":"2026-11-28T00:00:00Z","payload":{"id":"worker","session_id":"root"}}
    \\{"type":"token_usage_record","payload":{"thread_id":"parent","turn_id":"t","session_id":"worker","response_id":"resp-p","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"worker","turn_id":"t","session_id":"root","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"worker","turn_id":"t","response_id":"","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
    \\{"type":"token_usage_record","payload":{"turn_id":"t","response_id":"resp-n","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"","turn_id":"t","response_id":"resp-e","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
    \\
;

test "Codex usage record identity sets request keys and authorship" {
    var trace = try parseCodexUsage(std.testing.allocator, codex_usage_identity_trace, true);
    defer trace.deinit(std.testing.allocator);
    const events = trace.token_events.items;
    try std.testing.expectEqual(@as(usize, 5), events.len);
    const keys = [_]?[]const u8{ "parent:resp-p", null, null, null, null };
    const authors = [_]?[]const u8{ "elsewhere", "here", "here", null, null };
    for (events, keys, authors) |event, key, author| {
        try expectOptionalString(key, event.request_key);
        try expectOptionalString(author, event.request_record);
        try std.testing.expectEqualStrings("usable", event.quantity_state.?);
        try std.testing.expectEqualStrings("final", event.usage_finality.?);
    }

    // Without a primary session identity, authorship cannot be placed.
    const anonymous =
        \\{"type":"token_usage_record","payload":{"thread_id":"t","turn_id":"x","response_id":"r","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}
        \\
    ;
    var unplaced = try parseCodexUsage(std.testing.allocator, anonymous, true);
    defer unplaced.deinit(std.testing.allocator);
    try std.testing.expectEqual(TraceSource.codex, unplaced.source);
    try std.testing.expectEqual(@as(usize, 1), unplaced.token_events.items.len);
    try std.testing.expectEqualStrings("unplaced", unplaced.token_events.items[0].request_record.?);
    try std.testing.expectEqualStrings("t:r", unplaced.token_events.items[0].request_key.?);
}

fn expectOptionalString(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |text| {
        try std.testing.expectEqualStrings(text, actual orelse return error.TestExpectedEqual);
    } else {
        try std.testing.expect(actual == null);
    }
}

/// Each record's response_id names the expected quantity state.
const codex_usage_quantity_trace =
    \\{"type":"session_meta","payload":{"id":"s"}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"usable","usage":{"input_tokens":10,"cached_input_tokens":6,"cache_write_input_tokens":4,"output_tokens":3,"reasoning_output_tokens":3,"total_tokens":13}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"usable","usage":{"input_tokens":10.0,"output_tokens":2,"total_tokens":12,"cached_input_tokens":null}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"invalid","usage":{"input_tokens":10,"output_tokens":2,"total_tokens":13}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"invalid","usage":{"input_tokens":10,"cached_input_tokens":11,"output_tokens":2,"total_tokens":12}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"invalid","usage":{"input_tokens":10,"cached_input_tokens":6,"cache_write_input_tokens":5,"output_tokens":2,"total_tokens":12}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"invalid","usage":{"input_tokens":10,"output_tokens":2,"reasoning_output_tokens":3,"total_tokens":12}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"invalid","usage":{"input_tokens":-1,"output_tokens":2,"total_tokens":1}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"invalid","usage":{"input_tokens":"10","output_tokens":2,"total_tokens":12}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"invalid","usage":{"input_tokens":1.5,"output_tokens":2,"total_tokens":3.5}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"invalid","usage":{"input_tokens":9223372036854775807,"output_tokens":1,"total_tokens":0}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"invalid","usage":{"input_tokens":10,"output_tokens":2,"cached_input_tokens":-1}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"missing","usage":{"input_tokens":10,"output_tokens":2}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"missing","usage":{"input_tokens":10,"output_tokens":2,"total_tokens":null}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"missing","usage":{}}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"absent"}}
    \\{"type":"token_usage_record","payload":{"thread_id":"s","response_id":"absent","usage":[1]}}
    \\
;

test "Codex usage record counters fill a row only when consistent" {
    var trace = try parseCodexUsage(std.testing.allocator, codex_usage_quantity_trace, true);
    defer trace.deinit(std.testing.allocator);
    const events = trace.token_events.items;
    try std.testing.expectEqual(@as(usize, 16), events.len);
    for (events) |event| {
        const case = event.request_key.?["s:".len..];
        const absent = std.mem.eql(u8, case, "absent");
        const state = if (absent) "missing" else case;
        try std.testing.expectEqualStrings(state, event.quantity_state.?);
        try std.testing.expectEqual(!absent, event.has_last_usage);
        const usable = std.mem.eql(u8, case, "usable");
        try std.testing.expectEqual(usable, event.total_tokens != null);
        try std.testing.expectEqual(usable, event.last_input_tokens != null);
        try std.testing.expectEqual(usable, event.last_output_tokens != null);
        if (!usable) {
            try std.testing.expect(event.input_tokens == null);
            try std.testing.expect(event.cached_input_tokens == null);
            try std.testing.expect(event.cache_creation_input_tokens == null);
            try std.testing.expect(event.last_reasoning_output_tokens == null);
        }
    }
    // Boundaries: cached plus cache writes may equal input, reasoning may equal output.
    try std.testing.expectEqual(@as(?i64, 4), events[0].cache_creation_input_tokens);
    try std.testing.expectEqual(@as(?i64, 3), events[0].last_reasoning_output_tokens);
    // Omitted detail counters stay unknown rather than zero.
    try std.testing.expectEqual(@as(?i64, 10), events[1].input_tokens);
    try std.testing.expect(events[1].cached_input_tokens == null);
    try std.testing.expect(events[1].reasoning_output_tokens == null);
    try std.testing.expect(events[1].cache_creation_input_tokens == null);
}

test "Codex usage records are modeled only with an object payload" {
    const cases = [_]struct { line: []const u8, modeled: bool }{
        .{ .line = "{\"type\":\"token_usage_record\",\"payload\":{}}", .modeled = true },
        .{ .line = "{\"type\":\"token_usage_record\",\"payload\":[]}", .modeled = false },
        .{ .line = "{\"type\":\"token_usage_record\"}", .modeled = false },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            case.line,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expectEqual(case.modeled, isCodexModeledRecord(parsed.value.object));
    }
}

test "Codex usage records propagate allocation failure and clean partial rows" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        checkCodexUsageAllocation,
        .{},
    );
}

fn checkCodexUsageAllocation(allocator: std.mem.Allocator) !void {
    var trace = try parseCodexUsage(allocator, codex_usage_record_trace, true);
    defer trace.deinit(allocator);
    const events = trace.token_events.items;
    try std.testing.expectEqual(@as(usize, 3), events.len);
    try std.testing.expectEqualStrings("thread-a:resp-1", events[1].request_key.?);
}

test "bytes-backed trace parsing preserves the exact assistant occurrence line" {
    const source =
        \\{"type":"session_meta","timestamp":"2026-07-13T00:00:00Z","payload":{"id":"session-bytes"}}
        \\{"type":"event_msg","timestamp":"2026-07-13T00:00:01Z","payload":{"type":"task_started","turn_id":"turn-one"}}
        \\{"type":"response_item","timestamp":"2026-07-13T00:00:02Z","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"first"}]}}
        \\{"type":"event_msg","timestamp":"2026-07-13T00:00:03Z","payload":{"type":"agent_message","message":"selected"}}
        \\
    ;
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "/provenance/only.jsonl",
        source,
        nowRealtimeNs(std.testing.io),
        .{ .include_raw = true },
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), trace.turns.items[0].final_answer_line.?);
    try std.testing.expectEqualStrings("selected", trace.turns.items[0].final_answer.?);
    try std.testing.expectEqual(@as(i64, 1), trace.occurrences.items[2].turn_index.?);
    try std.testing.expectEqualStrings(
        "sha256:",
        trace.occurrences.items[2].sourceEventId()[0..7],
    );
    try std.testing.expect(!std.mem.eql(
        u8,
        trace.occurrences.items[2].sourceEventId(),
        trace.occurrences.items[3].sourceEventId(),
    ));
    try std.testing.expectEqualStrings(
        "{\"type\":\"response_item\"," ++
            "\"timestamp\":\"2026-07-13T00:00:02Z\"," ++
            "\"payload\":{\"type\":\"message\",\"role\":\"assistant\"," ++
            "\"content\":[{\"type\":\"output_text\",\"text\":\"first\"}]}}",
        trace.occurrences.items[2].raw_json.?,
    );
    try std.testing.expectEqual(
        TraceFormat.new_044_plus,
        trace.occurrences.items[2].format,
    );
}

test "tool summaries hand retained and undecided results to the parser before their body" {
    const allocator = std.testing.allocator;
    const source =
        \\{"type":"session_meta","payload":{"id":"s"}}
        \\{"type":"response_item","payload":{"type":"function_call","call_id":"x"}}
    ;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "s.jsonl", source, 0, .{});
    defer trace.deinit(allocator);
    const parser = TraceParser{
        .allocator = allocator,
        .trace = &trace,
        .options = .{ .codex_tool_prefix = 1 },
        .seen_messages = MessageDigestMap.init(allocator),
        .tool_lookup = .{ .enabled = true },
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var workers = WorkerGraphParser{};
    try workers.pending.put(scratch, "w", null);
    const tools = ToolPrefix{ .parser = &parser, .workers = &workers };
    const filter = fast_json.SummaryScanFilter.codex_trace_tool_prefix;
    const start =
        \\{"type":"response_item","payload":{"type":"function_call_output",
    ;
    for ([_][]const u8{
        start ++ "\"call_\\u0069d\":\"\\u0078\",\"output\":\"\\q\"}}",
        start ++ "\"call_id\":\"w\",\"output\":[\"\\q\"]}}",
        start ++ "\"id\":\"y\",\"output\":\"\\q\",\"call_id\":\"x\"}}",
        start ++ "\"stdout\":\"\\q\",\"call_id\":\"x\"}}",
    }) |line| {
        const summary = try fast_json.scanSummaryWithToolsLeaky(scratch, line, filter, tools);
        try std.testing.expect(summary == null);
        try std.testing.expectError(error.SyntaxError, fast_json.parseValueLeaky(scratch, line));
    }
    const omitted = start ++ "\"call_id\":\"y\",\"output\":\"\\q\"}}";
    try std.testing.expectError(
        error.SyntaxError,
        fast_json.scanSummaryWithToolsLeaky(scratch, omitted, filter, tools),
    );
}

test "Codex tool prefixes preserve late updates, omitted IDs, worker and message evidence" {
    const source =
        \\{"type":"session_meta","payload":{"id":"s"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"exec","call_id":"x"}}
        \\{"type":"response_item","payload":{"type":"custom_tool_call","name":"spawn_agent","call_id":"w"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_\u0069d":"\u0079","output":"orphan"}}
        \\{"type":"response_item","payload":{"type":"function_call","id":"y","name":"shell"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"bad","output":{"a":1,"a":2}}}
        \\{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"w","output":"{\"agent_id\":\"child\"}"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"x","turn_id":"t1","output":"late"}}
        \\{"type":"event_msg","payload":{"type":"agent_message","message":"answer"}}
        \\
    ;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var all = try parseSessionTraceBytes(io, alloc, "s.jsonl", source, 0, .{});
    defer all.deinit(alloc);
    try std.testing.expectEqual(3, all.tools.items.len);
    try std.testing.expectEqual(1, all.warnings.items.len);
    try std.testing.expectEqual(1, all.graph_edges.items.len);
    try std.testing.expectEqualStrings("late", all.tools.items[0].output_text.?);
    try std.testing.expectEqualStrings("y", all.tools.items[2].call_id.?);
    try std.testing.expectEqual(2, all.turns.items[0].tool_count);
    try std.testing.expectEqual(1, all.turns.items[1].tool_count);
    for (0..5) |limit| {
        var trace = try parseSessionTraceBytes(io, alloc, "s.jsonl", source, 0, .{
            .sparse_occurrences = true,
            .codex_tool_prefix = limit,
        });
        defer trace.deinit(alloc);
        const n = @min(limit, all.tools.items.len);
        try std.testing.expectEqualDeep(all.tools.items[0..n], trace.tools.items);
        try std.testing.expectEqualDeep(all.turns.items, trace.turns.items);
        try std.testing.expectEqualDeep(all.graph_edges.items, trace.graph_edges.items);
        try std.testing.expectEqualDeep(all.warnings.items, trace.warnings.items);
        try std.testing.expectEqual(0, trace.omitted_tool_call_ids.capacity());
        const last = trace.occurrences.items[trace.occurrences.items.len - 1];
        try std.testing.expectEqualDeep(all.occurrences.items[9], last);
        trace.releaseRecords(alloc);
        trace.releaseRecords(alloc);
        try std.testing.expectEqualStrings("s", trace.session.session_id.?);
    }
}

test "omitted Codex tool IDs survive line reuse and clean up on allocation failure" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        checkOmittedToolAllocation,
        .{},
    );
}

fn checkOmittedToolAllocation(allocator: std.mem.Allocator) !void {
    const source =
        \\{"type":"session_meta","payload":{"id":"s"}}
        \\{"type":"response_item","payload":{"type":"function_call","call_id":"\u0078"}}
        \\{"type":"response_item","payload":{"type":"function_call","call_id":"\u0079"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"x"}}
    ;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "s.jsonl", source, 0, .{
        .include_occurrences = false,
        .codex_tool_prefix = 0,
    });
    defer trace.deinit(allocator);
    try std.testing.expectEqual(2, trace.turns.items[0].tool_count);
    try std.testing.expectEqual(0, trace.tools.items.len);
    try std.testing.expectEqual(0, trace.omitted_tool_call_ids.capacity());
}

test "bounded tool retention still observes the retained call completion" {
    const source =
        \\{"type":"session_meta","timestamp":"2026-07-13T00:00:00Z","payload":{"id":"bounded-tools"}}
        \\{"type":"event_msg","timestamp":"2026-07-13T00:00:01Z","payload":{"type":"task_started","turn_id":"turn-one"}}
        \\{"type":"response_item","timestamp":"2026-07-13T00:00:02Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"omitted"}]}}
        \\{"type":"response_item","timestamp":"2026-07-13T00:00:03Z","payload":{"type":"function_call","name":"exec_command","call_id":"call-one","arguments":"{}"}}
        \\{"type":"response_item","timestamp":"2026-07-13T00:00:04Z","payload":{"type":"function_call","name":"exec_command","call_id":"call-two","arguments":"{}"}}
        \\{"type":"response_item","timestamp":"2026-07-13T00:00:05Z","payload":{"type":"function_call_output","call_id":"call-one","output":"done"}}
        \\
    ;
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "/provenance/bounded.jsonl",
        source,
        nowRealtimeNs(std.testing.io),
        .{
            .include_occurrences = false,
            .include_message_bodies = false,
            .max_tools = 1,
        },
    );
    defer trace.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), trace.occurrences.items.len);
    try std.testing.expect(trace.turns.items[0].user_message == null);
    try std.testing.expectEqual(@as(usize, 1), trace.tools.items.len);
    try std.testing.expectEqualStrings("call-one", trace.tools.items[0].call_id.?);
    try std.testing.expectEqualStrings("done", trace.tools.items[0].output_text.?);
    try std.testing.expectEqual(
        ToolLifecycleStatus.completed,
        trace.tools.items[0].lifecycle_status,
    );
}

test "bounded tool retention preserves newest-turn query semantics" {
    const source =
        \\{"type":"session_meta","timestamp":"2026-07-13T00:00:00Z","payload":{"id":"bounded-newest-tools"}}
        \\{"type":"event_msg","timestamp":"2026-07-13T00:00:01Z","payload":{"type":"task_started","turn_id":"turn-one"}}
        \\{"type":"response_item","timestamp":"2026-07-13T00:00:02Z","payload":{"type":"function_call","name":"exec_command","call_id":"call-one","arguments":"{}"}}
        \\{"type":"event_msg","timestamp":"2026-07-13T00:00:03Z","payload":{"type":"task_complete","turn_id":"turn-one"}}
        \\{"type":"event_msg","timestamp":"2026-07-13T00:00:04Z","payload":{"type":"task_started","turn_id":"turn-two"}}
        \\{"type":"response_item","timestamp":"2026-07-13T00:00:05Z","payload":{"type":"function_call","name":"exec_command","call_id":"call-two","arguments":"{}"}}
        \\{"type":"response_item","timestamp":"2026-07-13T00:00:06Z","payload":{"type":"function_call_output","call_id":"call-two","output":"newest"}}
        \\{"type":"response_item","timestamp":"2026-07-13T00:00:07Z","payload":{"type":"function_call_output","call_id":"call-one","output":"late-old-output"}}
        \\
    ;
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "/provenance/bounded-newest.jsonl",
        source,
        nowRealtimeNs(std.testing.io),
        .{
            .include_occurrences = false,
            .include_message_bodies = false,
            .max_tools = 1,
        },
    );
    defer trace.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), trace.tools.items.len);
    try std.testing.expectEqualStrings("call-two", trace.tools.items[0].call_id.?);
    try std.testing.expectEqualStrings("newest", trace.tools.items[0].output_text.?);
    try std.testing.expectEqualStrings("turn-two", trace.tools.items[0].turn_id.?);
    var tool_count: i64 = 0;
    for (trace.turns.items) |turn| tool_count += turn.tool_count;
    try std.testing.expectEqual(@as(i64, 2), tool_count);
}

test "canonical trace retains state and unknown carriers for exact consumers" {
    const source =
        "{\"record_type\":\"state\",\"payload\":{\"opaque\":true}}\n" ++
        "{\"type\":\"future_carrier\",\"payload\":{\"opaque\":true}}\n";
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "/provenance/only.jsonl",
        source,
        nowRealtimeNs(std.testing.io),
        .{},
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), trace.occurrences.items.len);
    try std.testing.expectEqualStrings("state", trace.occurrences.items[0].entry_type);
    try std.testing.expectEqualStrings("future_carrier", trace.occurrences.items[1].entry_type);
}

test "parseSessionSummaryTrace preserves session inventory fields" {
    const path = try testPath(
        std.testing.allocator,
        "libs/trace_core/testdata/new_044_plus.jsonl",
    );
    defer std.testing.allocator.free(path);
    var full = try parseSessionTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        path,
        .{ .ongoing_threshold_secs = 0 },
    );
    defer full.deinit(std.testing.allocator);
    var summary = try parseSessionSummaryTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        path,
        .{
            .ongoing_threshold_secs = 0,
        },
    );
    defer summary.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(full.session.session_id.?, summary.session.session_id.?);
    try std.testing.expectEqualStrings(full.session.start_time.?, summary.session.start_time.?);
    try std.testing.expectEqualStrings(full.session.end_time.?, summary.session.end_time.?);
    try std.testing.expectEqualStrings(full.session.cwd.?, summary.session.cwd.?);
    try std.testing.expectEqual(full.session.turn_count, summary.session.turn_count);
    try std.testing.expectEqual(full.session.total_tokens.?, summary.session.total_tokens.?);
    try std.testing.expectEqual(full.session.is_ongoing, summary.session.is_ongoing);
    try std.testing.expectEqualStrings(
        full.session.status_reason.?,
        summary.session.status_reason.?,
    );
}

test "first file-owner session metadata remains authoritative" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source =
        \\{"type":"session_meta","timestamp":"2026-07-13T00:00:00Z","payload":{"id":"worker","cwd":"/worker","cli_version":"2","model":"worker-model","git":{"branch":"feature","commit_hash":"worker-commit"}}}
        \\{"type":"session_meta","timestamp":"2026-07-13T00:00:01Z","payload":{"id":"parent","cwd":"/parent","cli_version":"1","model":"parent-model","git":{"branch":"main","commit_hash":"parent-commit"}}}
        \\
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "rollout-worker.jsonl", .data = source });
    const path = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        "rollout-worker.jsonl",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(path);

    var full = try parseSessionTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        path,
        .{},
    );
    defer full.deinit(std.testing.allocator);
    var summary = try parseSessionSummaryTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        path,
        .{},
    );
    defer summary.deinit(std.testing.allocator);

    for ([_]*const SessionRecord{ &full.session, &summary.session }) |session| {
        try std.testing.expectEqualStrings("worker", session.session_id.?);
        try std.testing.expectEqualStrings("/worker", session.cwd.?);
        try std.testing.expectEqualStrings("2", session.cli_version.?);
        try std.testing.expectEqualStrings("worker-model", session.model.?);
        try std.testing.expectEqualStrings("feature", session.git_branch.?);
        try std.testing.expectEqualStrings("worker-commit", session.git_commit_hash.?);
    }
    try std.testing.expectEqual(@as(usize, 2), full.occurrences.items.len);
    try std.testing.expectEqual(@as(usize, 1), full.warnings.items.len);
    try std.testing.expectEqual(@as(usize, 1), summary.warnings.items.len);
}

test "parseSessionTrace reconstructs old synthetic turns" {
    const path = try testPath(
        std.testing.allocator,
        "libs/trace_core/testdata/old_2025_08_root_meta.jsonl",
    );
    defer std.testing.allocator.free(path);
    var trace = try parseSessionTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        path,
        .{
            .ongoing_threshold_secs = 0,
        },
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("old-session", trace.session.session_id.?);
    try std.testing.expectEqual(@as(usize, 2), trace.turns.items.len);
    try std.testing.expectEqualStrings("turn-1", trace.turns.items[0].turn_id);
    try std.testing.expectEqualStrings("turn-2", trace.turns.items[1].turn_id);
    var summary = try parseSessionSummaryTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        path,
        .{ .ongoing_threshold_secs = 0 },
    );
    defer summary.deinit(std.testing.allocator);
    try expectSameSessionFacts(trace.session, summary.session);
    try std.testing.expectEqual(2, summary.session.turn_count);
    const reason = summary.session.status_reason.?;
    try std.testing.expectEqualStrings("synthetic_message_boundary", reason);
    try std.testing.expect(!summary.session.is_ongoing);
}

test "parseSessionTrace reports lifecycle and graph edges" {
    const path = try testPath(
        std.testing.allocator,
        "libs/trace_core/testdata/tools.jsonl",
    );
    defer std.testing.allocator.free(path);
    var trace = try parseSessionTrace(
        std.testing.io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        path,
        .{
            .ongoing_threshold_secs = 0,
        },
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expect(trace.tools.items.len >= 7);
    try std.testing.expectEqual(@as(usize, 1), trace.graph_edges.items.len);
    try std.testing.expectEqualStrings("worker", trace.graph_edges.items[0].worker_session_id.?);
    var saw_unresolved = false;
    for (trace.tools.items) |tool| {
        if (tool.lifecycle_status == .unresolved) saw_unresolved = true;
    }
    try std.testing.expect(saw_unresolved);
}

const allocation_trace =
    \\{"timestamp":"2026-01-01T00:00:00Z","type":"session_meta","payload":{"id":"session","cwd":"/tmp","git":{"commit_hash":"abc"}}}
    \\{"timestamp":"2026-01-01T00:00:01Z","type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}
    \\{"type":"event_msg","payload":{"type":"user_message","message":"first message"}}
    \\{"type":"response_item","payload":{"type":"function_call","call_id":"call","name":"exec_command","arguments":"{\"cmd\":\"echo hi\",\"cwd\":\"/tmp\"}"}}
    \\{"type":"event_msg","payload":{"type":"exec_command_end","call_id":"call","output":"hi","exit_code":0,"duration_ms":1}}
    \\{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":10}}}}
    \\{"type":"event_msg","payload":{"type":"collab_agent_spawn_end","call_id":"worker","new_thread_id":"child","prompt":"work","status":"running"}}
    \\{"timestamp":"2026-01-01T00:00:02Z","type":"event_msg","payload":{"type":"task_complete"}}
    \\{bad
;

test "full trace propagates allocation failure and cleans every partial result" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        checkFullTraceAllocation,
        .{},
    );
}

fn checkFullTraceAllocation(allocator: std.mem.Allocator) !void {
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "trace.jsonl",
        allocation_trace,
        0,
        .{
            .include_raw = true,
            .include_token_events = true,
        },
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
    try std.testing.expectEqual(@as(usize, 2), trace.tools.items.len);
    try std.testing.expectEqual(@as(usize, 1), trace.warnings.items.len);
    try std.testing.expectEqualStrings("first message", trace.turns.items[0].user_message.?);
    try std.testing.expectEqualStrings("hi", trace.tools.items[0].output_text.?);
}

test "summary trace propagates allocation failure and cleans every partial result" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        checkSummaryAllocation,
        .{},
    );
}

fn checkSummaryAllocation(allocator: std.mem.Allocator) !void {
    var reader = std.Io.Reader.fixed(allocation_trace);
    var trace = try parseSessionSummaryTraceReader(
        std.testing.io,
        allocator,
        "trace.jsonl",
        &reader,
        0,
        .{},
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 1), trace.session.turn_count);
    try std.testing.expectEqual(@as(i64, 1), trace.session.spawned_worker_count);
}

test "raw event propagates allocation failure and cleans every acquired field" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        checkRawEventAllocation,
        .{},
    );
}

fn checkRawEventAllocation(allocator: std.mem.Allocator) !void {
    const line =
        \\{"timestamp":"2026-01-01T00:00:00Z","type":"event_msg","payload":{"type":"user_message","message":"hi"}}
    ;
    var event = (try parseRawTraceEvent(allocator, "trace.jsonl", 1, line)).?;
    defer event.deinit(allocator);
    try std.testing.expectEqualStrings("user_message", event.event_type.?);
}

test "parse scratch retains at most one MiB after small large small records" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var scratch = ParseScratch.init(counted.allocator());
    defer scratch.deinit();
    const first = (try scratch.parse("{\"value\":\"first\"}")).?;
    const owned = try std.testing.allocator.dupe(u8, stringField(first, "value").?);
    defer std.testing.allocator.free(owned);
    scratch.reset();
    try std.testing.expect(
        counted.allocated_bytes - counted.freed_bytes <= scratch_retention_limit,
    );

    var line = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer line.deinit();
    try line.writer.writeAll("{\"value\":\"");
    for (0..scratch_retention_limit + 1) |_| try line.writer.writeAll("\\u0061");
    try line.writer.writeAll("\"}");
    const large = (try scratch.parse(line.written())).?;
    try std.testing.expectEqual(scratch_retention_limit + 1, stringField(large, "value").?.len);
    try std.testing.expect(scratch.arena.queryCapacity() > scratch_retention_limit);
    scratch.reset();
    try std.testing.expect(
        counted.allocated_bytes - counted.freed_bytes <= scratch_retention_limit,
    );
    const last = (try scratch.parse("{\"value\":\"last\"}")).?;
    try std.testing.expectEqualStrings("last", stringField(last, "value").?);
    try std.testing.expectEqualStrings("first", owned);
}

test "scratch drops oversized storage if optional shrinking allocation fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var scratch = ParseScratch.init(failing.allocator());
    defer scratch.deinit();
    const temporary = try scratch.arena.allocator().alloc(u8, scratch_retention_limit * 2);
    @memset(temporary, 0);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    scratch.reset();
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), scratch.arena.queryCapacity());
    failing.fail_index = std.math.maxInt(usize);
    const parsed = (try scratch.parse("{\"value\":\"after failed shrink\"}")).?;
    try std.testing.expectEqualStrings("after failed shrink", stringField(parsed, "value").?);
}

test "tool lookup preserves duplicate declarations and latest completion" {
    const input =
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}
        \\{"type":"response_item","payload":{"type":"function_call","call_id":"call","name":"exec_command","arguments":"{}"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"call","output":"first"}}
        \\{"type":"response_item","payload":{"type":"function_call","call_id":"call","name":"replacement","arguments":"{}"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"call","output":"last"}}
    ;
    for ([_]?usize{ null, 1 }) |limit| {
        var trace = try parseSessionTraceBytes(
            std.testing.io,
            std.testing.allocator,
            "trace.jsonl",
            input,
            0,
            .{
                .max_tools = limit,
            },
        );
        defer trace.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), trace.tools.items.len);
        try std.testing.expectEqual(@as(i64, 1), trace.turns.items[0].tool_count);
        try std.testing.expectEqualStrings("exec_command", trace.tools.items[0].tool_name.?);
        try std.testing.expectEqualStrings("last", trace.tools.items[0].output_text.?);
        try std.testing.expectEqual(@as(?i64, 2), trace.tools.items[0].declared_line);
        try std.testing.expectEqual(@as(?i64, 5), trace.tools.items[0].finalized_line);
    }
}

test "tool lookup borrows stable row keys across growth and keeps latest matching row" {
    const allocator = std.testing.allocator;
    var trace = CanonicalSessionTrace{
        .session = try SessionRecord.init(allocator, "trace.jsonl"),
    };
    defer trace.deinit(allocator);
    var lookup = ToolLookup{ .enabled = true };
    defer lookup.deinit(allocator);
    var turn: ?usize = null;
    const turn_index = try startTurn(allocator, &trace, "trace.jsonl", &turn, "turn", null);
    for (0..96) |index| {
        var tool = try initToolRecord(allocator, &trace, turn_index, "same-call");
        var transferred = false;
        errdefer if (!transferred) tool.deinit(allocator);
        try trace.tools.append(allocator, tool);
        transferred = true;
        try lookup.remember(allocator, &trace);
        try std.testing.expectEqual(index, lookup.find(&trace, "same-call").?);
        try std.testing.expectEqual(index >= ToolLookup.scan_tools_max, lookup.promoted);
    }
    try std.testing.expectEqual(@as(?usize, null), lookup.find(&trace, "missing"));
}

test "tool lookup promotes without losing earlier rows or exposing partial state on OOM" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        exerciseToolLookupPromotion,
        .{},
    );
}

fn exerciseToolLookupPromotion(allocator: std.mem.Allocator) !void {
    var trace = CanonicalSessionTrace{
        .session = try SessionRecord.init(allocator, "trace.jsonl"),
    };
    defer trace.deinit(allocator);
    var lookup = ToolLookup{ .enabled = true };
    defer lookup.deinit(allocator);
    var current: ?usize = null;
    const turn = try startTurn(allocator, &trace, "trace.jsonl", &current, "turn", null);
    for (0..ToolLookup.scan_tools_max + 1) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "call-{d}", .{index});
        var tool = try initToolRecord(allocator, &trace, turn, name);
        trace.tools.append(allocator, tool) catch |err| {
            tool.deinit(allocator);
            return err;
        };
        lookup.remember(allocator, &trace) catch |err| {
            try std.testing.expect(!lookup.promoted);
            try std.testing.expectEqual(@as(?usize, 0), lookup.find(&trace, "call-0"));
            return err;
        };
        if (index < ToolLookup.scan_tools_max) {
            try std.testing.expectEqual(@as(u32, 0), lookup.by_call_id.capacity());
        }
    }
    try std.testing.expect(lookup.promoted);
    try std.testing.expectEqual(@as(?usize, 0), lookup.find(&trace, "call-0"));
    try std.testing.expectEqual(@as(?usize, 64), lookup.find(&trace, "call-64"));
    try std.testing.expectEqual(@as(?usize, null), lookup.find(&trace, "missing"));
}

const fork_graph_source =
    \\{"ordinal":0,"type":"session_meta","timestamp":"2026-11-08T12:00:00Z","payload":{"id":"child","parent_thread_id":"controller","forked_from_id":"history-parent","subagent_history_start_ordinal":6,"cwd":"/child"}}
    \\{"ordinal":1,"type":"session_meta","payload":{"id":"history-parent","forked_from_id":"grandparent","cwd":"/parent"}}
    \\{"ordinal":2,"type":"session_meta","payload":{"id":"grandparent","cwd":"/grandparent"}}
    \\{"ordinal":3,"type":"event_msg","payload":{"type":"sub_agent_activity","event_id":"old-spawn","agent_thread_id":"old-worker","agent_path":"/root/old","kind":"started"}}
    \\{"ordinal":6,"type":"event_msg","payload":{"type":"task_started","turn_id":"owned"}}
    \\{"ordinal":7,"type":"event_msg","payload":{"type":"sub_agent_activity","event_id":"new-spawn","agent_thread_id":"new-worker","agent_path":"/root/child/new","kind":"started"}}
;

test "fork metadata and worker ownership respect recorded ordinal boundary" {
    var reader = std.Io.Reader.fixed(fork_graph_source);
    var full = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "fork.jsonl",
        fork_graph_source,
        0,
        .{},
    );
    defer full.deinit(std.testing.allocator);
    var summary = try parseSessionSummaryTraceReader(
        std.testing.io,
        std.testing.allocator,
        "fork.jsonl",
        &reader,
        0,
        .{},
    );
    defer summary.deinit(std.testing.allocator);
    for ([_]*CanonicalSessionTrace{ &full, &summary }) |trace| {
        try std.testing.expectEqual(@as(usize, 0), trace.warnings.items.len);
        try std.testing.expectEqualStrings("child", trace.session.session_id.?);
        try std.testing.expectEqualStrings("/child", trace.session.cwd.?);
        try std.testing.expectEqualStrings("history-parent", trace.session.parent_session_id.?);
        try std.testing.expectEqualStrings("forked_from_id", trace.session.parent_relation.?);
        try std.testing.expectEqualStrings("controller", trace.session.control_parent_session_id.?);
        try std.testing.expect(!trace.session.lineage_conflict);
        try std.testing.expectEqual(@as(i64, 1), trace.session.spawned_worker_count);
        try std.testing.expectEqual(@as(usize, 2), trace.graph_edges.items.len);
        const incoming = trace.graph_edges.items[0];
        try std.testing.expectEqualStrings("controller", incoming.parent_session_id.?);
        try std.testing.expectEqualStrings("child", incoming.worker_session_id.?);
        try std.testing.expect(incoming.parent_path == null);
        try std.testing.expectEqualStrings("fork.jsonl", incoming.worker_path.?);
        try std.testing.expectEqualStrings(
            "new-worker",
            trace.graph_edges.items[1].worker_session_id.?,
        );
    }
    try std.testing.expectEqual(@as(usize, 6), full.occurrences.items.len);
    try std.testing.expectEqual(@as(i64, 1), full.turns.items[0].spawned_worker_count);
}

test "matching ancestor metadata outside inherited prefix remains a warning" {
    const source =
        \\{"ordinal":0,"type":"session_meta","payload":{"id":"child","forked_from_id":"parent","subagent_history_start_ordinal":10}}
        \\{"ordinal":10,"type":"session_meta","payload":{"id":"parent"}}
    ;
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "late.jsonl",
        source,
        0,
        .{},
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), trace.warnings.items.len);
    try std.testing.expectEqual(@as(usize, 0), trace.graph_edges.items.len);
    try std.testing.expect(!trace.session.is_external_worker);
}

const spawn_graph_source =
    \\{"type":"session_meta","payload":{"id":"parent"}}
    \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}
    \\{"type":"response_item","payload":{"type":"function_call","name":"collaboration.spawn_agent","call_id":"v2","arguments":"{}"}}
    \\{"type":"event_msg","payload":{"type":"sub_agent_activity","event_id":"v2","agent_thread_id":"v2-worker","agent_path":"/root/v2","kind":"started"}}
    \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"v2","output":"{\"task_name\":\"/root/v2\"}"}}
    \\{"type":"event_msg","payload":{"type":"sub_agent_activity","event_id":"v2","agent_thread_id":"v2-worker","agent_path":"/root/v2","kind":"started"}}
    \\{"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"v1","arguments":"{}"}}
    \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"v1","output":[{"type":"text","text":"{\"agent_id\":\"v1-worker\",\"nickname\":\"One\"}"}]}}
    \\{"type":"event_msg","payload":{"type":"collab_agent_spawn_end","call_id":"v1","new_thread_id":"v1-worker"}}
    \\{"type":"event_msg","payload":{"type":"collab_agent_spawn_end","call_id":"failed","new_thread_id":null,"status":"not_found"}}
    \\{"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"failed-result","arguments":"{}"}}
    \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"failed-result","success":false,"output":"{\"agent_id\":\"not-created\"}"}}
    \\{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"quoted","arguments":"{}"}}
    \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"quoted","output":"{\"agent_id\":\"quoted-worker\"}"}}
    \\{"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"pending","arguments":"{}"}}
;

test "worker graph combines confirmed modern and legacy sources once" {
    try exerciseSpawnGraph(std.testing.allocator);
}

test "worker graph survives every allocation failure" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        exerciseSpawnGraph,
        .{},
    );
}

fn exerciseSpawnGraph(allocator: std.mem.Allocator) !void {
    var reader = std.Io.Reader.fixed(spawn_graph_source);
    var full = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "spawns.jsonl",
        spawn_graph_source,
        0,
        .{ .max_tools = 0 },
    );
    defer full.deinit(allocator);
    var summary = try parseSessionSummaryTraceReader(
        std.testing.io,
        allocator,
        "spawns.jsonl",
        &reader,
        0,
        .{},
    );
    defer summary.deinit(allocator);
    for ([_]*CanonicalSessionTrace{ &full, &summary }) |trace| {
        try std.testing.expectEqual(@as(i64, 2), trace.session.spawned_worker_count);
        try std.testing.expectEqual(@as(usize, 2), trace.graph_edges.items.len);
        try std.testing.expectEqualStrings(
            "v2-worker",
            trace.graph_edges.items[0].worker_session_id.?,
        );
        try std.testing.expectEqualStrings("/root/v2", trace.graph_edges.items[0].agent_path.?);
        try std.testing.expectEqualStrings(
            "v1-worker",
            trace.graph_edges.items[1].worker_session_id.?,
        );
        try std.testing.expectEqualStrings("One", trace.graph_edges.items[1].agent_nickname.?);
        try std.testing.expectEqual(@as(usize, 0), trace.warnings.items.len);
    }
    try std.testing.expectEqual(@as(i64, 2), full.turns.items[0].spawned_worker_count);
}

test "successful task-path spawn preserves unresolved thread identity" {
    const source =
        \\{"type":"session_meta","payload":{"id":"parent"}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"v2","arguments":"{}"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"v2","output":"{\"task_name\":\"/root/worker\"}"}}
    ;
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "task-path.jsonl",
        source,
        0,
        .{},
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i64, 1), trace.session.spawned_worker_count);
    try std.testing.expectEqual(@as(usize, 1), trace.graph_edges.items.len);
    try std.testing.expect(trace.graph_edges.items[0].worker_session_id == null);
    try std.testing.expectEqualStrings("/root/worker", trace.graph_edges.items[0].agent_path.?);
}

test "spawn results in text-like output blocks supply worker edges" {
    const source =
        \\{"type":"session_meta","payload":{"id":"parent"}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"input","arguments":"{}"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"input","output":[{"type":"input_text","text":"{\"agent_id\":\"input-worker\"}"}]}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"output","arguments":"{}"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"output","output":[{"type":"output_text","text":"{\"agent_id\":\"output-worker\"}"}]}}
    ;
    for ([_]bool{ false, true }) |spaced| {
        var traces = try workerGraphTestTraces(source, spaced);
        defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
        for (&traces) |*trace| {
            try std.testing.expectEqual(@as(i64, 2), trace.session.spawned_worker_count);
            try std.testing.expectEqual(@as(usize, 2), trace.graph_edges.items.len);
            try std.testing.expectEqualDeep(
                @as(?[]const u8, "input-worker"),
                trace.graph_edges.items[0].worker_session_id,
            );
            try std.testing.expectEqualDeep(
                @as(?[]const u8, "output-worker"),
                trace.graph_edges.items[1].worker_session_id,
            );
        }
    }
}

test "legacy worker metadata supplies a graph edge but fork ancestry alone does not" {
    const source =
        \\{"type":"session_meta","payload":{"id":"child","forked_from_id":"history","source":{"subagent":{"thread_spawn":{"parent_thread_id":"controller","agent_path":"/root/child"}}}}}
    ;
    var trace = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "child.jsonl",
        source,
        0,
        .{},
    );
    defer trace.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i64, 0), trace.session.spawned_worker_count);
    try std.testing.expectEqual(@as(usize, 1), trace.graph_edges.items.len);
    try std.testing.expectEqualStrings(
        "controller",
        trace.graph_edges.items[0].parent_session_id.?,
    );
    try std.testing.expectEqualStrings("history", trace.session.parent_session_id.?);
    try std.testing.expectEqualStrings("/root/child", trace.graph_edges.items[0].agent_path.?);
}

test "fork worker attribution refuses missing and fractional record ordinals" {
    for ([_][]const u8{ "", "\"ordinal\":1.5,", "\"ordinal\":-1," }) |ordinal| {
        const source = try std.testing.allocator.print(
            "{{\"ordinal\":0,\"type\":\"session_meta\",\"payload\":{{" ++
                "\"id\":\"child\",\"subagent_history_start_ordinal\":10}}}}\n" ++
                "{{{s}\"type\":\"event_msg\",\"payload\":{{\"type\":" ++
                "\"sub_agent_activity\",\"agent_thread_id\":\"worker\",\"kind\":\"started\"}}}}\n",
            .{ordinal},
        );
        defer std.testing.allocator.free(source);
        var trace = try parseSessionTraceBytes(
            std.testing.io,
            std.testing.allocator,
            "ordinal.jsonl",
            source,
            0,
            .{},
        );
        defer trace.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(i64, 0), trace.session.spawned_worker_count);
        try std.testing.expectEqual(@as(usize, 0), trace.graph_edges.items.len);
        try std.testing.expectEqual(@as(usize, 1), trace.warnings.items.len);
    }
}

test "token assertion count includes zero and incomplete tuples but excludes neutral events" {
    const source =
        \\{"type":"session_meta","payload":{"id":"tokens"}}
        \\{"type":"event_msg","payload":{"type":"token_count","info":null}}
        \\{"type":"event_msg","payload":{"type":"token_count","info":{"rate_limits":{}}}}
        \\{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":0}}}}
        \\{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{}}}}
        \\{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{},"last_token_usage":{}}}}
    ;
    var reader = std.Io.Reader.fixed(source);
    var full = try parseSessionTraceBytes(
        std.testing.io,
        std.testing.allocator,
        "tokens.jsonl",
        source,
        0,
        .{ .include_token_events = true },
    );
    defer full.deinit(std.testing.allocator);
    var summary = try parseSessionSummaryTraceReader(
        std.testing.io,
        std.testing.allocator,
        "tokens.jsonl",
        &reader,
        0,
        .{},
    );
    defer summary.deinit(std.testing.allocator);
    var assertions: i64 = 0;
    for (full.token_events.items) |event| {
        if (event.has_total_usage or event.has_last_usage) assertions += 1;
    }
    try std.testing.expectEqual(@as(i64, 3), assertions);
    try std.testing.expectEqual(assertions, full.session.token_usage_observation_count);
    try std.testing.expectEqual(assertions, summary.session.token_usage_observation_count);
}

fn workerGraphTestTraces(source: []const u8, spaced: bool) ![2]CanonicalSessionTrace {
    const allocator = std.testing.allocator;
    const formatted = try std.mem.replaceOwned(
        u8,
        allocator,
        source,
        "\":",
        if (spaced) "\" : " else "\":",
    );
    defer allocator.free(formatted);
    var full = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "worker.jsonl",
        formatted,
        0,
        .{},
    );
    errdefer full.deinit(allocator);
    var reader = std.Io.Reader.fixed(formatted);
    const summary = try parseSessionSummaryTraceReader(
        std.testing.io,
        allocator,
        "worker.jsonl",
        &reader,
        0,
        .{},
    );
    return .{ full, summary };
}

const parity_first_lines = [_][]const u8{
    \\{"timestamp":"2026-07-26T10:00:00Z","type":"session_meta","payload":{"id":"s#","cwd":"/repo"}}
    ,
    \\{"timestamp":"2026-07-26T10:00:00Z","type":"session_meta","payload":{"id":"s#","forked_from_id":"p#","subagent_history_start_ordinal":2}}
    ,
    \\{"timestamp":"2026-07-26T10:00:00Z","ordinal":2,"type":"session_meta","payload":{"id":"s#","forked_from_id":"p#","history_mode":"paginated","forked_from_ordinal_exclusive":2,"history_base":{"thread_id":"p#","end_ordinal_exclusive":2,"end_byte_offset":64}}}
    ,
    \\{"type":"session_meta","payload":{"id":"s#","source":{"subagent":{"thread_spawn":{"parent_thread_id":"c#"}}}}}
    ,
    \\{"payload":{"type":"session_meta","id":"s#"}}
    ,
    \\{"id":"s#","timestamp":"2026-07-26T10:00:00Z"}
    ,
    \\{"timestamp":"2026-07-26T10:00:00Z","type":"turn_context","payload":{"model":"first"}}
    ,
    "",
};

const parity_lines = [_][]const u8{
    \\{"timestamp":"2026-07-26T10:00:01Z","type":"turn_context","payload":{"model":"m#","cwd":"/r#"}}
    ,
    \\{"timestamp":"2026-07-26T10:00:01Z","type":"turn_context","model":"m#","cwd":"/r#"}
    ,
    \\{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"t#","service_tier":"tier#"}}}
    ,
    \\{"type":"event_msg","payload":{"type":"thread_name_updated","thread_name":"name#"}}
    ,
    \\{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":#}}}}
    ,
    \\{"type":"event_msg","payload":{"type":"token_count","last_token_usage":{"total_tokens":#}}}
    ,
    \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn#"}}
    ,
    \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn#"}}
    ,
    \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn#","last_agent_message":null,"error":{"message":"err#","codex_error_info":"cyber_policy"}}}
    ,
    \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn#","error":null}}
    ,
    \\{"type":"event_msg","payload":{"type":"collab_agent_spawn_end","call_id":"c#","new_thread_id":"w#"}}
    ,
    \\{"ordinal":#,"type":"event_msg","payload":{"type":"sub_agent_activity","event_id":"e#","agent_thread_id":"w#","agent_path":"/root/w#","kind":"started"}}
    ,
    \\{"type":"event_msg","payload":{"meta":{"type":"response_item"},"type":"sub_agent_activity","event_id":"e#","agent_thread_id":"w#","kind":"started"}}
    ,
    \\{"payload":{"type":"collab_agent_spawn_end","call_id":"c#","new_thread_id":"w#"},"type":"event_msg"}
    ,
    \\{"type":"event_msg","payload":{"type":"sub\u005fagent_activity","event_id":"e#","agent_thread_id":"w#","kind":"started"}}
    ,
    \\{"type":"event_msg","payload":{"type":"thread\u005fsettings_applied","thread_settings":{"model":"x#"}}}
    ,
    \\{"timestamp":"2026-07-26T10:00:02Z","type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"c#","arguments":"{}"}}
    ,
    \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"c#","output":"{\"agent_id\":\"w#\"}"}}
    ,
    \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"c#","output":"{\"task_name\":\"/root/w#\"}"}}
    ,
    \\{"type":"response_item","payload":{"type":"function_call","arguments":"{}","call_id":"c#","name":"collaboration.spawn_agent"}}
    ,
    \\{"type":"function_call","name":"spawn_agent","call_id":"c#","arguments":"{}"}
    ,
    \\{"type":"function_call_output","call_id":"c#","output":"{\"agent_id\":\"w#\"}"}
    ,
    \\{"type":"response_item","payload":{"type":"custom_tool_call","name":"spawn_agent","call_id":"c#","input":"{}"}}
    ,
    \\{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c#","output":"{\"agent_id\":\"w#\"}"}}
    ,
    \\{"call_id":"c#","name":"spawn_agent","arguments":"{}"}
    ,
    \\{"call_id":"c#","output":"{\"agent_id\":\"w#\"}"}
    ,
    \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"token_count #"}]}}
    ,
    \\{"type":"event_msg","payload":{"type":"agent_message","message":"sub_agent_activity spawn_agent #"}}
    ,
    \\{"record_type":"state","timestamp":"2026-07-26T10:00:0#Z"}
    ,
    \\{"type":"session_meta","payload":{"id":"s#"}}
    ,
    \\{"type":"event_msg","payload":{"type":"token_count"
    ,
    \\[#]
    ,
    "",
};

fn appendParityLine(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    template: []const u8,
    random: std.Random,
) !void {
    const digit: u8 = '0' + random.uintLessThan(u8, 3);
    const spaced = random.uintLessThan(u8, 4) == 0;
    for (template, 0..) |byte, index| {
        const separator = byte == '"' and index + 1 < template.len and template[index + 1] == ':';
        if (byte == '#') {
            try out.append(allocator, digit);
        } else if (spaced and separator) {
            try out.appendSlice(allocator, "\" ");
        } else {
            try out.append(allocator, byte);
        }
    }
    try out.append(allocator, '\n');
}

fn expectSameSessionFacts(full: SessionRecord, summary: SessionRecord) !void {
    const fields = .{
        "session_id",                     "cwd",                           "git_branch",
        "git_commit_hash",                "git_repository_url",            "originator",
        "cli_version",                    "model",                         "model_provider",
        "thread_name",                    "is_external_worker",            "is_inline_worker",
        "spawned_worker_count",           "root_session_id",               "parent_session_id",
        "parent_relation",                "control_parent_session_id",     "forked_from_session_id",
        "subagent_history_start_ordinal", "token_usage_observation_count", "lineage_conflict",
        "service_tier",                   "source_format",                 "start_time",
        "end_time",                       "first_user_prompt",             "last_user_prompt",
        "turn_count",                     "status_reason",                 "is_ongoing",
    };
    inline for (fields) |name| {
        std.testing.expectEqualDeep(@field(full, name), @field(summary, name)) catch |err| {
            std.debug.print("session field {s} differs\n", .{name});
            return err;
        };
    }
}

fn expectParsersAgree(bytes: []const u8) !void {
    const allocator = std.testing.allocator;
    var reader = std.Io.Reader.fixed(bytes);
    const io = std.testing.io;
    const summary_result =
        parseSessionSummaryTraceReader(io, allocator, "p.jsonl", &reader, 0, .{});
    var full = parseSessionTraceBytes(io, allocator, "p.jsonl", bytes, 0, .{}) catch |err| {
        if (summary_result) |value| {
            var summary = value;
            summary.deinit(allocator);
            return error.TestUnexpectedResult;
        } else |summary_err| return std.testing.expectEqual(err, summary_err);
    };
    defer full.deinit(allocator);
    var summary = try summary_result;
    defer summary.deinit(allocator);
    try expectSameSessionFacts(full.session, summary.session);
    try std.testing.expectEqualDeep(full.graph_edges.items, summary.graph_edges.items);
    try std.testing.expectEqualDeep(full.warnings.items, summary.warnings.items);
}

test "summary and full parses agree on every shared session fact" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed_9a7e);
    const random = prng.random();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    for (0..512) |_| {
        bytes.clearRetainingCapacity();
        const first = parity_first_lines[random.uintLessThan(usize, parity_first_lines.len)];
        try appendParityLine(allocator, &bytes, first, random);
        for (0..random.uintLessThan(usize, 16)) |_| {
            const line = parity_lines[random.uintLessThan(usize, parity_lines.len)];
            try appendParityLine(allocator, &bytes, line, random);
        }
        expectParsersAgree(bytes.items) catch |err| {
            std.debug.print("parity counterexample:\n{s}\n", .{bytes.items});
            return err;
        };
    }
}

test "unlocated forks warn only for spawns that establish a worker" {
    const source =
        \\{"type":"session_meta","payload":{"id":"child","forked_from_id":"history"}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"functions.spawn_agent","call_id":"declared","arguments":"{}"}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"functions.spawn_agent","call_id":"failed","arguments":"{}"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"failed","output":"{\"error\":\"denied\"}"}}
        \\{"type":"event_msg","payload":{"type":"collab_agent_spawn_end","call_id":"gone","new_thread_id":null,"status":"not_found"}}
        \\
    ;
    for ([_]bool{ false, true }) |spaced| {
        var traces = try workerGraphTestTraces(source, spaced);
        defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
        for (&traces) |*trace| {
            try std.testing.expectEqual(@as(usize, 0), trace.graph_edges.items.len);
            try std.testing.expectEqual(@as(usize, 0), trace.warnings.items.len);
            try std.testing.expectEqual(@as(i64, 0), trace.session.spawned_worker_count);
        }
    }
}

test "fork worker attribution requires a history boundary even with record ordinals" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |with_ordinals| {
        const source = try allocator.print(
            "{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"child\"," ++
                "\"forked_from_id\":\"history\",\"parent_thread_id\":\"controller\"}}}}\n" ++
                "{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"history\"}}}}\n" ++
                "{{{s}\"type\":\"response_item\",\"payload\":{{\"type\":\"function_call\"," ++
                "\"name\":\"functions.spawn_agent\",\"call_id\":\"old\"," ++
                "\"arguments\":\"{{}}\"}}}}\n" ++
                "{{{s}\"type\":\"response_item\",\"payload\":{{" ++
                "\"type\":\"function_call_output\",\"call_id\":\"old\"," ++
                "\"output\":\"{{\\\"agent_id\\\":\\\"old-worker\\\"}}\"}}}}\n" ++
                "{{{s}\"type\":\"event_msg\",\"payload\":{{\"type\":\"collab_agent_spawn_end\"," ++
                "\"sender_thread_id\":\"child\",\"new_thread_id\":\"event-worker\"}}}}\n" ++
                "{{{s}\"type\":\"event_msg\",\"payload\":{{\"type\":\"sub_agent_activity\"," ++
                "\"agent_thread_id\":\"activity-worker\",\"kind\":\"started\"}}}}\n",
            .{
                if (with_ordinals) "\"ordinal\":1," else "",
                if (with_ordinals) "\"ordinal\":2," else "",
                if (with_ordinals) "\"ordinal\":3," else "",
                if (with_ordinals) "\"ordinal\":4," else "",
            },
        );
        defer allocator.free(source);
        for ([_]bool{ false, true }) |spaced| {
            var traces = try workerGraphTestTraces(source, spaced);
            defer for (&traces) |*trace| trace.deinit(allocator);
            for (&traces) |*trace| {
                try std.testing.expectEqual(@as(i64, 0), trace.session.spawned_worker_count);
                try std.testing.expectEqual(@as(usize, 1), trace.graph_edges.items.len);
                try std.testing.expectEqualStrings(
                    "controller",
                    trace.graph_edges.items[0].parent_session_id.?,
                );
                try std.testing.expectEqualStrings(
                    "child",
                    trace.graph_edges.items[0].worker_session_id.?,
                );
                try std.testing.expectEqual(@as(usize, 3), trace.warnings.items.len);
                for (trace.warnings.items) |warning| {
                    try std.testing.expect(std.mem.containsAtLeast(
                        u8,
                        warning,
                        1,
                        "missing or invalid inherited-history boundary",
                    ));
                }
            }
            try std.testing.expectEqual(@as(usize, 6), traces[0].occurrences.items.len);
            try std.testing.expectEqual(@as(usize, 2), traces[0].tools.items.len);
            try std.testing.expectEqual(@as(i64, 0), traces[0].turns.items[0].spawned_worker_count);
        }
    }
}

test "root and control-only spawns and ordinal-proven fork spawns remain attributable" {
    const cases = [_]struct { meta: []const u8, with_boundary: bool, incoming_edges: usize }{
        .{ .meta = "\"id\":\"parent\"", .with_boundary = false, .incoming_edges = 0 },
        .{
            .meta = "\"id\":\"parent\",\"parent_thread_id\":\"controller\"",
            .with_boundary = false,
            .incoming_edges = 1,
        },
        .{ .meta = "\"id\":\"parent\",\"forked_from_id\":\"history\"," ++
            "\"subagent_history_start_ordinal\":10", .with_boundary = true, .incoming_edges = 0 },
    };
    for (cases) |case| {
        const allocator = std.testing.allocator;
        const source = try allocator.print(
            "{{\"type\":\"session_meta\",\"payload\":{{{s}}}}}\n" ++
                "{{{s}\"type\":\"response_item\",\"payload\":{{\"type\":\"function_call\"," ++
                "\"name\":\"spawn_agent\",\"call_id\":\"own\",\"arguments\":\"{{}}\"}}}}\n" ++
                "{{{s}\"type\":\"response_item\",\"payload\":{{" ++
                "\"type\":\"function_call_output\"," ++
                "\"call_id\":\"own\"," ++
                "\"output\":\"{{\\\"agent_id\\\":\\\"own-worker\\\"}}\"}}}}\n" ++
                "{{{s}\"type\":\"event_msg\",\"payload\":{{\"type\":\"sub_agent_activity\"," ++
                "\"agent_thread_id\":\"activity-worker\",\"kind\":\"started\"}}}}\n",
            .{
                case.meta,
                if (case.with_boundary) "\"ordinal\":10," else "",
                if (case.with_boundary) "\"ordinal\":11," else "",
                if (case.with_boundary) "\"ordinal\":12," else "",
            },
        );
        defer allocator.free(source);
        for ([_]bool{ false, true }) |spaced| {
            var traces = try workerGraphTestTraces(source, spaced);
            defer for (&traces) |*trace| trace.deinit(allocator);
            for (&traces) |*trace| {
                try std.testing.expectEqual(@as(i64, 2), trace.session.spawned_worker_count);
                try std.testing.expectEqual(case.incoming_edges + 2, trace.graph_edges.items.len);
                const outgoing = trace.graph_edges.items[case.incoming_edges];
                try std.testing.expectEqualStrings("parent", outgoing.parent_session_id.?);
                try std.testing.expectEqualStrings("own-worker", outgoing.worker_session_id.?);
                try std.testing.expectEqual(@as(usize, 0), trace.warnings.items.len);
            }
            try std.testing.expectEqual(@as(i64, 2), traces[0].turns.items[0].spawned_worker_count);
        }
    }
}

test "summary parsing applies compact thread settings like the full parser" {
    const source =
        \\{"timestamp":"2026-07-26T10:00:00Z","type":"session_meta","payload":{"id":"settings"}}
        \\{"timestamp":"2026-07-26T10:00:01Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-test","service_tier":"flex"}}}
    ;
    for ([_]bool{ false, true }) |spaced| {
        var traces = try workerGraphTestTraces(source, spaced);
        defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
        for (&traces) |*trace| {
            try std.testing.expectEqualDeep(@as(?[]const u8, "gpt-test"), trace.session.model);
            try std.testing.expectEqualDeep(@as(?[]const u8, "flex"), trace.session.service_tier);
        }
    }
}

test "summary retains later noncompact metadata without timestamps" {
    const source =
        \\{"type":"session_meta","payload":{"id":"owner"}}
        \\{"type":"session_meta","payload":{"id":"unrelated"}}
    ;
    for ([_]bool{ false, true }) |spaced| {
        var traces = try workerGraphTestTraces(source, spaced);
        defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
        for (&traces) |*trace| {
            try std.testing.expectEqualStrings("owner", trace.session.session_id.?);
            try std.testing.expectEqual(@as(usize, 1), trace.warnings.items.len);
            try std.testing.expect(std.mem.containsAtLeast(
                u8,
                trace.warnings.items[0],
                1,
                "conflicting later session_meta unrelated",
            ));
        }
    }
}

test "session identity comes only from the first line" {
    const late_meta =
        \\{"type":"turn_context","payload":{"cwd":"/repo"}}
        \\{"type":"session_meta","payload":{"id":"late","forked_from_id":"parent"}}
    ;
    const late_pi = "\n{\"type\":\"session\",\"version\":3,\"id\":\"late-pi\"}\n";
    for ([_]bool{ false, true }) |spaced| {
        var traces = try workerGraphTestTraces(late_meta, spaced);
        defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
        for (&traces) |*trace| {
            try std.testing.expect(trace.session.session_id == null);
            try std.testing.expect(trace.session.parent_session_id == null);
            try std.testing.expect(trace.session.forked_from_session_id == null);
            try std.testing.expectEqual(@as(usize, 1), trace.warnings.items.len);
            try std.testing.expect(std.mem.containsAtLeast(
                u8,
                trace.warnings.items[0],
                1,
                "session_meta late after the first line establishes no session identity",
            ));
        }
        try std.testing.expectError(
            error.UnclassifiedSessionFormat,
            workerGraphTestTraces(late_pi, spaced),
        );
    }
}
test {
    _ = fast_json;
    _ = claude_parser;
    _ = @import("zstd_decoder.zig");
    _ = @import("claude_usage.zig");
    _ = @import("claude_turns.zig");
    _ = @import("claude_tokens.zig");
    _ = antigravity_parser;
    _ = @import("antigravity_usage.zig");
    _ = @import("antigravity_turns.zig");
    _ = @import("antigravity_tools.zig");
    _ = @import("antigravity_discovery.zig");
}

test "Codex summary skips only records without a conflicting Antigravity signature" {
    const allocator = std.testing.allocator;
    const header = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"codex\"}}\n";
    const agy = ",\"source\":\"MODEL\",\"status\":\"DONE\"";
    const step = ",\"step_index\":2";
    for ([_][]const u8{ "event_msg", "response_item" }) |kind| {
        for ([_][]const u8{
            step,
            step ++ ",\"payload\":null",
            step ++ ",\"payload\":[]",
            step ++ ",\"payload\":\"text\"",
            ",\"step\\u005findex\":2",
            ",\"\\u0073tep_index\":2",
            step ++ ",\"payload\":{\"type\":\"other\"},\"record_type\":\"future\"",
            step ++ ",\"payload\":{},\"record\\u005ftype\":\"future\"",
        }) |extra| {
            const bytes = try allocator.print("{s}{{\"type\":\"{s}\"{s}" ++ agy ++ "}}", .{
                header, kind, extra,
            });
            defer allocator.free(bytes);
            inline for (.{ parseSessionTraceReader, parseSessionSummaryTraceReader }) |parse| {
                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(error.UnsupportedSessionFormat, parse(
                    std.testing.io,
                    allocator,
                    "trace.jsonl",
                    &reader,
                    0,
                    .{},
                ));
            }
        }
        const valid = try allocator.print("{s}{{\"type\":\"{s}\"" ++ step ++ agy ++
            ",\"payload\":{{\"type\":\"other\"}}}}", .{ header, kind });
        defer allocator.free(valid);
        inline for (.{ parseSessionTraceReader, parseSessionSummaryTraceReader }) |parse| {
            var reader = std.Io.Reader.fixed(valid);
            var parsed = try parse(std.testing.io, allocator, "trace.jsonl", &reader, 0, .{});
            defer parsed.deinit(allocator);
            try std.testing.expectEqual(TraceSource.codex, parsed.source);
        }
    }
}

test "format probe reports the first positive signature without a canonical path vote" {
    const allocator = std.testing.allocator;
    const codex = "{\"type\":\"event_msg\",\"payload\":{}}\n";
    const claude = "{\"type\":\"user\",\"uuid\":\"user\",\"sessionId\":\"session\"}\n";
    const pi = "{\"type\":\"session\",\"id\":\"pi\"}\n";
    const agy = "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"GENERIC\",\"status\":\"DONE\"}";
    const blank_array: [claude_parser.prefix_lines_max]u8 = @splat('\n');
    const blanks = &blank_array;
    const Case = struct { bytes: []const u8, source: TraceSource };
    for ([_]Case{
        .{ .bytes = "", .source = .none },
        .{ .bytes = "not JSON\n{}\n", .source = .none },
        .{ .bytes = "not JSON\n" ++ codex ++ agy, .source = .codex },
        .{ .bytes = pi ++ codex, .source = .pi },
        .{ .bytes = "{}\n" ++ claude ++ codex, .source = .claude },
        .{ .bytes = "\n" ++ agy, .source = .antigravity },
        .{ .bytes = blanks ++ agy, .source = .none },
    }) |case| {
        var reader = std.Io.Reader.fixed(case.bytes);
        var probe = try readDiscoveryPrefixAlloc(allocator, &reader, 1024);
        defer probe.deinit(allocator);
        try std.testing.expectEqual(case.source, probe.source);
        try std.testing.expectEqualSlices(u8, case.bytes, probe.bytes);
    }
}

test {
    _ = git_repo;
    _ = sqlite_readonly;
    _ = antigravity_discovery.summary_db;
}

fn extractCodexToolFileOps(
    allocator: std.mem.Allocator,
    rec: *ToolLifecycleRecord,
    name: []const u8,
) !void {
    if (rec.kind == .patch_apply or std.mem.eql(u8, name, "apply_patch")) {
        if (rec.input_text) |patch| try extractApplyPatchPaths(allocator, rec, patch);
        return;
    }
    const op: FileOp = if (oneOfString(name, &.{ "read_file", "view_file", "read" }))
        .read
    else if (oneOfString(name, &.{ "edit_file", "edit" }))
        .edit
    else if (oneOfString(name, &.{ "write_file", "write" }))
        .write
    else
        return;
    rec.file_op = op;
    const raw = rec.arguments_json orelse return;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const path = stringField(parsed.value.object, "path") orelse
        stringField(parsed.value.object, "file_path") orelse
        stringField(parsed.value.object, "Path") orelse return;
    try appendUniquePath(allocator, &rec.touched_paths, path);
}

fn applyPatchChanges(
    allocator: std.mem.Allocator,
    rec: *ToolLifecycleRecord,
    changes: std.json.Value,
) !void {
    const json = try stringifyJsonValue(allocator, changes);
    freeOpt(allocator, rec.patch_changes_json);
    rec.patch_changes_json = json;
    if (changes != .object) return;
    var it = changes.object.iterator();
    while (it.next()) |kv| {
        const change = valueObject(kv.value_ptr.*) orelse continue;
        const kind = stringField(change, "type") orelse stringField(change, "kind") orelse continue;
        const op: FileOp = if (std.mem.eql(u8, kind, "add"))
            .write
        else if (std.mem.eql(u8, kind, "delete"))
            .delete
        else if (std.mem.eql(u8, kind, "update"))
            .edit
        else
            continue;
        try appendUniquePath(allocator, &rec.touched_paths, kv.key_ptr.*);
        if (stringField(change, "move_path")) |target| {
            try appendUniquePath(allocator, &rec.touched_paths, target);
        }
        mergePatchOp(rec, op);
    }
}

fn mergePatchOp(rec: *ToolLifecycleRecord, op: FileOp) void {
    rec.file_op = if (rec.file_op == null or rec.file_op == op) op else .edit;
}

fn extractApplyPatchPaths(
    allocator: std.mem.Allocator,
    rec: *ToolLifecycleRecord,
    patch: []const u8,
) !void {
    const headers = [_]struct { marker: []const u8, op: FileOp }{
        .{ .marker = "*** Add File: ", .op = .write },
        .{ .marker = "*** Update File: ", .op = .edit },
        .{ .marker = "*** Delete File: ", .op = .delete },
        .{ .marker = "*** Move to: ", .op = .edit },
    };
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        for (headers) |header| {
            if (!std.mem.startsWith(u8, line, header.marker)) continue;
            const path = std.mem.trim(u8, line[header.marker.len..], " \t\r\n");
            try appendUniquePath(allocator, &rec.touched_paths, path);
            mergePatchOp(rec, header.op);
            break;
        }
    }
}

test "Codex summaries ignore late state markers and discard malformed skipped lines" {
    const raw = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"cx\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2025-01-01T10:00:00Z\"," ++
        "\"payload\":{\"type\":\"agent_message\"},\"record_type\":\"state\"}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-01-01T10:00:01Z\"," ++
        "\"payload\":{\"type\":\"user_message\",\"message\":\"needle\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-01-01T10:00:02Z\"," ++
        "\"payload\":{\"type\":\"agent_message\",\"message\":\"answer\"}} trailing\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-01-01T10:00:03Z\"," ++
        "\"payload\":{\"type\":\"agent_message\",\"message\":}}\n";
    var traces = try workerGraphTestTraces(raw, false);
    defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
    for (&traces) |*trace| {
        const expected = "2026-01-01T10:00:01Z";
        try std.testing.expectEqualStrings(expected, trace.session.start_time.?);
        try std.testing.expectEqualStrings(expected, trace.session.end_time.?);
        try std.testing.expectEqual(2, trace.warnings.items.len);
        for (trace.warnings.items) |warning| {
            try std.testing.expect(std.mem.endsWith(u8, warning, "malformed JSONL skipped"));
        }
    }
    try std.testing.expectEqualDeep(traces[0].warnings.items, traces[1].warnings.items);
}

test "Codex summary tracks earlier open turns and named events after synthetic starts" {
    const raw =
        \\{"type":"session_meta","payload":{"id":"cx"}}
        \\{"role":"user","content":"first"}
        \\{"role":"user","content":"second"}
        \\{"role":"assistant","content":"done"}
    ;
    const close_first =
        \\{"type":"event_msg","payload":{"type":"agent_message","turn_id":"turn-1"}}
        \\{"type":"event_msg","payload":{"type":"task_complete"}}
    ;
    inline for (.{ raw, raw ++ "\n" ++ close_first }, 0..) |body, index| {
        var traces = try workerGraphTestTraces(body, false);
        defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
        try expectSameSessionFacts(traces[0].session, traces[1].session);
        const reason = if (index == 0) "stale_ongoing_file" else "synthetic_message_boundary";
        try std.testing.expectEqualStrings(reason, traces[1].session.status_reason.?);
    }
}

test "Codex timestamps prefer the root on parsed and skipped lines and fall back to payload" {
    const header = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"cx\"}}\n";
    const cases = [_]struct { record: []const u8, expected: []const u8 }{
        .{
            .record = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\"," ++
                "\"message\":\"needle\",\"timestamp\":\"2025-01-01T00:00:00Z\"}," ++
                "\"timestamp\":\"2026-01-01T00:00:00Z\"}",
            .expected = "2026-01-01T00:00:00Z",
        },
        .{
            .record = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_message\"," ++
                "\"timestamp\":\"nested\"},\"time\\u0073tamp\":\"root\"}",
            .expected = "root",
        },
        .{
            .record = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_message\"," ++
                "\"meta\":{\"timestamp\":\"ignored\"},\"timestamp\":\"payload\"}}",
            .expected = "payload",
        },
    };
    inline for (cases) |case| {
        var traces = try workerGraphTestTraces(header ++ case.record, false);
        defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
        for (&traces) |*trace| {
            try std.testing.expectEqualStrings(case.expected, trace.session.start_time.?);
            try std.testing.expectEqualStrings(case.expected, trace.session.end_time.?);
        }
    }
}

test "Codex standalone messages and both tool pairs populate turns and results" {
    const raw =
        \\{"type":"session_meta","payload":{"id":"cx"}}
        \\{"type":"function_call","name":"missing_id"}
        \\{"type":"message","role":"user","content":"first"}
        \\{"type":"function_call","call_id":"a","name":"exec","arguments":"{}"}
        \\{"type":"function_call_output","call_id":"a","output":"alpha"}
        \\{"type":"custom_tool_call","call_id":"b","name":"wait","input":"{}"}
        \\{"type":"custom_tool_call_output","call_id":"b","output":"beta"}
        \\{"type":"message","role":"assistant","content":"answer"}
        \\{"type":"message","role":"user","content":"last"}
    ;
    var traces = try workerGraphTestTraces(raw, false);
    defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
    for (&traces) |*trace| {
        try std.testing.expectEqual(2, trace.session.turn_count);
        try std.testing.expectEqualStrings("first", trace.session.first_user_prompt.?);
        try std.testing.expectEqualStrings("last", trace.session.last_user_prompt.?);
    }
    const full = &traces[0];
    try std.testing.expectEqual(2, full.turns.items.len);
    const first = full.turns.items[0];
    try std.testing.expectEqualStrings("first", first.user_message.?);
    try std.testing.expectEqualStrings("answer", first.final_answer.?);
    try std.testing.expectEqualStrings("last", full.turns.items[1].user_message.?);
    try std.testing.expectEqual(2, first.tool_count);
    try std.testing.expectEqual(2, full.tools.items.len);
    try std.testing.expectEqual(9, full.occurrences.items.len);
    try std.testing.expect(full.occurrences.items[2].message_visible);
    for (full.tools.items, [_][]const u8{ "alpha", "beta" }, 0..) |tool, text, index| {
        try std.testing.expectEqual(first.turn_index, tool.turn_index.?);
        try std.testing.expectEqual(ToolLifecycleStatus.completed, tool.lifecycle_status);
        try std.testing.expectEqualStrings(text, tool.output_text.?);
        const output = full.occurrences.items[4 + 2 * index];
        try std.testing.expectEqual(first.turn_index, output.turn_index.?);
        const finalized_line: usize = @intCast(tool.finalized_line.?);
        try std.testing.expectEqual(output.line_number, finalized_line);
        try std.testing.expect(std.mem.containsAtLeast(
            u8,
            tool.output_parts_json.?,
            1,
            output.sourceEventId(),
        ));
    }
}

test "Codex standalone response items use the active turn or open a synthetic one" {
    const header = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"cx\"}}\n";
    const message = "{\"type\":\"message\",\"role\":\"user\",\"content\":\"go\"}\n";
    const start = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n";
    const done = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\"}}\n";
    const failed = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"error\"}}\n";
    const tool = "{\"type\":\"function_call\",\"name\":\"exec\",\"call_id\":\"a\"}";
    inline for (.{
        header ++ start ++ message ++ message ++ tool ++ "\n",
        header ++ message ++ tool ++ "\n",
        header ++ tool ++ "\n",
        header ++ "{\"type\":\"response_item\",\"payload\":" ++ tool ++ "}\n",
    }) |body| {
        inline for (.{ .{ done, "task_complete" }, .{ failed, "error" } }) |end| {
            var traces = try workerGraphTestTraces(body ++ end[0], false);
            defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
            for (&traces) |*trace| {
                try std.testing.expectEqual(1, trace.session.turn_count);
                try std.testing.expectEqualStrings(end[1], trace.session.status_reason.?);
            }
        }
    }
}

test "Codex and Pi workspace fallback ignores empty cwd and preserves spaces" {
    inline for (.{ "", " " }) |cwd| {
        const field = "\"cwd\":\"" ++ cwd ++ "\"";
        for ([_][]const u8{
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"cx\"," ++ field ++ "}}",
            "{\"type\":\"session\",\"version\":3,\"id\":\"pi\"," ++ field ++ "}",
        }) |header| {
            var traces = try workerGraphTestTraces(header, false);
            defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
            for (&traces) |*trace| {
                const paths = trace.session.workspace_paths_json;
                if (cwd.len == 0) {
                    try std.testing.expect(paths == null);
                } else {
                    try std.testing.expectEqualStrings("[\" \"]", paths.?);
                }
            }
        }
    }
}

test "codex response_item user prompts and apply_patch file_ops match full and summary" {
    const allocator = std.testing.allocator;
    const raw =
        \\{"type":"session_meta","timestamp":"2026-12-19T10:00:00Z","payload":{"id":"cx-1","cwd":"/repo"}}
        \\{"type":"response_item","timestamp":"2026-12-19T10:00:01Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /repo"}]}}
        \\{"type":"response_item","timestamp":"2026-12-19T10:00:02Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"First real prompt"}]}}
        \\{"type":"response_item","timestamp":"2026-12-19T10:00:03Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<skill>\n<name>seq</name>"}]}}
        \\{"type":"response_item","timestamp":"2026-12-19T10:00:04Z","payload":{"type":"custom_tool_call","call_id":"c1","name":"apply_patch","input":"*** Begin Patch\n*** Update File: src/a.zig\n*** Add File: src/b.zig\n*** End Patch"}}
        \\{"type":"response_item","timestamp":"2026-12-19T10:00:05Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Final follow-up"}]}}
        \\
    ;
    var r_full: std.Io.Reader = .fixed(raw);
    var full = try parseSessionTraceReader(std.testing.io, allocator, "cx.jsonl", &r_full, 0, .{});
    defer full.deinit(allocator);
    var r_sum: std.Io.Reader = .fixed(raw);
    var sum = try parseSessionSummaryTraceReader(
        std.testing.io,
        allocator,
        "cx.jsonl",
        &r_sum,
        0,
        .{},
    );
    defer sum.deinit(allocator);
    try std.testing.expectEqualStrings("First real prompt", full.session.first_user_prompt.?);
    try std.testing.expectEqual(2, full.turns.items.len);
    try std.testing.expectEqualStrings("First real prompt", full.turns.items[0].user_message.?);
    try std.testing.expectEqualStrings("Final follow-up", full.turns.items[1].user_message.?);
    try std.testing.expectEqualStrings("Final follow-up", full.session.last_user_prompt.?);
    try std.testing.expectEqualStrings("First real prompt", sum.session.first_user_prompt.?);
    try std.testing.expectEqualStrings("Final follow-up", sum.session.last_user_prompt.?);
    try std.testing.expectEqualStrings("[\"/repo\"]", full.session.workspace_paths_json.?);
    try std.testing.expectEqual(@as(usize, 1), full.tools.items.len);
    try std.testing.expectEqual(FileOp.edit, full.tools.items[0].file_op.?);
    try std.testing.expectEqualStrings(
        "[\"src/a.zig\",\"src/b.zig\"]",
        full.tools.items[0].touched_paths_json.?,
    );
}

test "Codex injected messages cannot create turns or replace a human prompt" {
    const raw =
        \\{"type":"session_meta","payload":{"id":"cx"}}
        \\{"type":"event_msg","payload":{"type":"user_message","message":"<environment_context>"}}
        \\{"role":"user","content":"# AGENTS.md instructions for project"}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t"}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":"<skill>"}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":"real prompt"}}
        \\{"type":"event_msg","payload":{"type":"user_message","message":"<turn_aborted>"}}
    ;
    const allocator = std.testing.allocator;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "cx.jsonl", raw, 0, .{});
    defer trace.deinit(allocator);
    try std.testing.expectEqual(1, trace.turns.items.len);
    try std.testing.expectEqualStrings("real prompt", trace.turns.items[0].user_message.?);
    try std.testing.expectEqualStrings("real prompt", trace.session.last_user_prompt.?);
    try std.testing.expectEqual(true, trace.turns.items[0].is_active_branch);
    try std.testing.expect(!trace.session.has_non_linear_branches);
    try std.testing.expectEqual(7, trace.occurrences.items.len);
}

test "Codex prompts that open with unrelated XML stay visible to turns and excerpts" {
    const raw =
        \\{"type":"session_meta","payload":{"id":"cx"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t"}}
        \\{"type":"event_msg","payload":{"type":"user_message","message":"<permissionsPolicy>strict</permissionsPolicy>\nPlease audit this XML"}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":"<permissions instructions>sandbox</permissions instructions>"}}
    ;
    const prompt = "<permissionsPolicy>strict</permissionsPolicy>\nPlease audit this XML";
    const allocator = std.testing.allocator;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "cx.jsonl", raw, 0, .{});
    defer trace.deinit(allocator);
    try std.testing.expectEqual(1, trace.turns.items.len);
    try std.testing.expectEqualStrings(prompt, trace.turns.items[0].user_message.?);
    try std.testing.expectEqualStrings(prompt, trace.session.first_user_prompt.?);
    try std.testing.expectEqualStrings(prompt, trace.session.last_user_prompt.?);
    var reader: std.Io.Reader = .fixed(raw);
    var summary = try parseSessionSummaryTraceReader(
        std.testing.io,
        allocator,
        "cx.jsonl",
        &reader,
        0,
        .{},
    );
    defer summary.deinit(allocator);
    try std.testing.expectEqualStrings(prompt, summary.session.first_user_prompt.?);
    try std.testing.expectEqualStrings(prompt, summary.session.last_user_prompt.?);
}

test "Codex image-only user events open turns but empty or injected events do not" {
    const allocator = std.testing.allocator;
    const event = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",";
    const Case = struct { payload: []const u8, opens: bool };
    for ([_]Case{
        .{
            .payload = "\"message\":\"\",\"images\":[\"data:image/png;base64,AA==\"]",
            .opens = true,
        },
        .{ .payload = "\"message\":\" \\t\",\"local_images\":[\"a.png\"]", .opens = true },
        .{ .payload = "\"message\":\" \\t\",\"images\":[],\"local_images\":[]", .opens = false },
        .{ .payload = "\"message\":\"\"", .opens = false },
        .{ .payload = "\"message\":\"<skill>\",\"images\":[\"x\"]", .opens = false },
    }) |case| {
        const body = try std.mem.concat(allocator, u8, &.{ event, case.payload, "}}" });
        defer allocator.free(body);
        const options: TraceParseOptions = .{ .as_of_ns = 0 };
        const io = std.testing.io;
        var trace = try parseSessionTraceBytes(io, allocator, "cx.jsonl", body, 0, options);
        defer trace.deinit(allocator);
        var reader = std.Io.Reader.fixed(body);
        const parse = parseSessionSummaryTraceReader;
        var summary = try parse(io, allocator, "cx.jsonl", &reader, 0, options);
        defer summary.deinit(allocator);
        try expectSameSessionFacts(trace.session, summary.session);
        try std.testing.expectEqual(case.opens, summary.session.is_ongoing);
        const expected = if (case.opens) "fresh_ongoing_turn" else "no_turns";
        try std.testing.expectEqualStrings(expected, summary.session.status_reason.?);
        try std.testing.expectEqual(@intFromBool(case.opens), trace.turns.items.len);
        try std.testing.expect(trace.session.first_user_prompt == null);
        if (case.opens) try std.testing.expectEqualStrings("", trace.turns.items[0].user_message.?);
    }
}

test "Codex image-only user messages open synthetic turns" {
    const response_items =
        \\{"type":"session_meta","payload":{"id":"cx"}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"first"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"one"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_image","image_url":"data:image/png;base64,AA=="}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"two"}]}}
    ;
    const legacy =
        \\{"type":"session_meta","payload":{"id":"cx"}}
        \\{"role":"user","content":[{"type":"input_text","text":"first"}]}
        \\{"role":"assistant","content":[{"type":"output_text","text":"one"}]}
        \\{"role":"user","content":[{"type":"input_image","image_url":"data:image/png;base64,AA=="}]}
        \\{"role":"assistant","content":[{"type":"output_text","text":"two"}]}
    ;
    const allocator = std.testing.allocator;
    for ([_][]const u8{ response_items, legacy }) |raw| {
        var trace = try parseSessionTraceBytes(std.testing.io, allocator, "cx.jsonl", raw, 0, .{});
        defer trace.deinit(allocator);
        try std.testing.expectEqual(2, trace.turns.items.len);
        try std.testing.expectEqualStrings("first", trace.turns.items[0].user_message.?);
        try std.testing.expectEqualStrings("one", trace.turns.items[0].final_answer.?);
        try std.testing.expectEqualStrings("", trace.turns.items[1].user_message.?);
        try std.testing.expectEqualStrings("two", trace.turns.items[1].final_answer.?);
        try std.testing.expectEqualStrings("first", trace.session.last_user_prompt.?);
    }
}

test "touched paths keep significant whitespace and reject only empty paths" {
    const allocator = std.testing.allocator;
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    for ([_][]const u8{ "", "/repo ", "/repo", "/repo ", " lead/a.zig" }) |path| {
        try appendUniquePath(allocator, &paths, path);
    }
    try std.testing.expectEqual(3, paths.items.len);
    try std.testing.expectEqualStrings("/repo ", paths.items[0]);
    try std.testing.expectEqualStrings("/repo", paths.items[1]);
    try std.testing.expectEqualStrings(" lead/a.zig", paths.items[2]);
}

test "Codex structured paths keep trailing spaces while patch header framing is trimmed" {
    const raw =
        \\{"type":"session_meta","payload":{"id":"cx"}}
        \\{"type":"event_msg","payload":{"type":"patch_apply_begin","call_id":"a","changes":{"dir /a.zig ":{"type":"add","content":"x"}}}}
        \\{"type":"response_item","payload":{"type":"custom_tool_call","call_id":"b","name":"apply_patch","input":"*** Begin Patch\n*** Update File: src/b.zig \r\n*** End Patch"}}
    ;
    const allocator = std.testing.allocator;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "cx.jsonl", raw, 0, .{});
    defer trace.deinit(allocator);
    const tools = trace.tools.items;
    try std.testing.expectEqual(2, tools.len);
    try std.testing.expectEqualStrings("[\"dir /a.zig \"]", tools[0].touched_paths_json.?);
    try std.testing.expectEqualStrings("[\"src/b.zig\"]", tools[1].touched_paths_json.?);
}

test "Codex patches retain structured begin evidence and ignore counters" {
    const raw =
        \\{"type":"session_meta","payload":{"id":"cx"}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"apply_patch","call_id":"a","arguments":"{}"}}
        \\{"type":"event_msg","payload":{"type":"patch_apply_begin","call_id":"a","changes":{"one":{"type":"add","content":"x"},"files":1}}}
        \\{"type":"event_msg","payload":{"type":"patch_apply_begin","call_id":"b","changes":{"two":{"type":"delete","content":"y"}}}}
        \\{"type":"event_msg","payload":{"type":"patch_apply_end","call_id":"a","success":true}}
        \\{"type":"event_msg","payload":{"type":"patch_apply_end","call_id":"b","success":false}}
        \\{"type":"event_msg","payload":{"type":"patch_apply_end","call_id":"c","changes":{"files":1}}}
        \\{"type":"event_msg","payload":{"type":"patch_apply_end","call_id":"d","changes":{"x":{"type":"add"},"y":{"type":"delete"}}}}
        \\{"type":"event_msg","payload":{"type":"patch_apply_end","call_id":"e","changes":{"u":{"type":"update","move_path":"v"}}}}
        \\{"type":"response_item","payload":{"type":"function_call","call_id":"f","name":"apply_patch","arguments":"{\"input\":\"*** Add File: f\"}"}}
        \\{"type":"response_item","payload":{"type":"function_call","call_id":"g","name":"apply_patch","arguments":"{\"patch\":\"*** Delete File: g\"}"}}
    ;
    const allocator = std.testing.allocator;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "cx.jsonl", raw, 0, .{});
    defer trace.deinit(allocator);
    const tools = trace.tools.items;
    try std.testing.expectEqual(7, tools.len);
    try std.testing.expect(!tools[0].hasFailedOutputPart());
    try std.testing.expect(tools[1].hasFailedOutputPart());
    try std.testing.expect(tools[0].patch_changes_json != null);
    try std.testing.expect(tools[2].touched_paths_json == null);
    const ops = [_]?FileOp{ .write, .delete, null, .edit, .edit, .write, .delete };
    for (tools, ops) |tool, expected| try std.testing.expectEqual(expected, tool.file_op);
    try std.testing.expectEqualStrings("[\"one\"]", tools[0].touched_paths_json.?);
    try std.testing.expectEqualStrings("[\"two\"]", tools[1].touched_paths_json.?);
    try std.testing.expectEqualStrings("[\"x\",\"y\"]", tools[3].touched_paths_json.?);
    try std.testing.expectEqualStrings("[\"u\",\"v\"]", tools[4].touched_paths_json.?);
    try std.testing.expectEqualStrings("[\"f\"]", tools[5].touched_paths_json.?);
    try std.testing.expectEqualStrings("[\"g\"]", tools[6].touched_paths_json.?);
}

test "Codex output parts retain explicit failures across subsequent results" {
    const raw =
        \\{"type":"session_meta","payload":{"id":"cx"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"a","output":[{"type":"text","text":"oops","is_error":true}]}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"a","output":[{"type":"text","text":"ok","is_error":false}]}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"b","output":[{"type":"text","text":"oops","exit_code":-1}]}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"c","exit_code":1,"output":[{"type":"text","text":"ok","exit_code":0}]}}
    ;
    const allocator = std.testing.allocator;
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "cx.jsonl", raw, 0, .{});
    defer trace.deinit(allocator);
    try std.testing.expectEqual(3, trace.tools.items.len);
    try std.testing.expect(trace.tools.items[0].hasFailedOutputPart());
    try std.testing.expect(trace.tools.items[1].hasFailedOutputPart());
    try std.testing.expect(!trace.tools.items[2].hasFailedOutputPart());
}

test "Pi infers file operations for undeclared tool results" {
    const allocator = std.testing.allocator;
    const raw = "{\"type\":\"session\",\"version\":3,\"id\":\"pi-fp\",\"cwd\":\"/repo\"}\n" ++
        "{\"type\":\"message\",\"id\":\"u\",\"parentId\":null,\"message\":" ++
        "{\"role\":\"user\",\"content\":\"Save it\"}}\n" ++
        "{\"type\":\"message\",\"id\":\"r\",\"parentId\":\"u\",\"message\":" ++
        "{\"role\":\"toolResult\",\"toolCallId\":\"t\",\"toolName\":\"write\"," ++
        "\"content\":\"done\"}}\n";
    var trace = try parseSessionTraceBytes(std.testing.io, allocator, "pi.jsonl", raw, 0, .{});
    defer trace.deinit(allocator);
    try std.testing.expectEqual(1, trace.tools.items.len);
    const tool = trace.tools.items[0];
    try std.testing.expect(tool.declared_line == null);
    try std.testing.expectEqual(FileOp.write, tool.file_op.?);
    try std.testing.expectEqual(0, tool.touched_paths.items.len);
}

test "pi file tools populate file_op and touched_paths_json" {
    const allocator = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"pi-fp","timestamp":"2026-12-19T10:00:00Z","cwd":"/repo"}
        \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-12-19T10:00:01Z","message":{"role":"user","content":"Check a.zig"}}
        \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-12-19T10:00:02Z","message":{"role":"assistant","content":[{"type":"toolCall","id":"t1","name":"read","arguments":{"path":"src/a.zig"}},{"type":"toolCall","id":"t2","name":"edit","arguments":{"path":"src/a.zig"}}],"stopReason":"toolUse"}}
        \\
    ;
    var r: std.Io.Reader = .fixed(raw);
    var trace = try parseSessionTraceReader(std.testing.io, allocator, "pi.jsonl", &r, 0, .{});
    defer trace.deinit(allocator);
    try std.testing.expectEqualStrings("Check a.zig", trace.session.first_user_prompt.?);
    try std.testing.expectEqual(@as(usize, 2), trace.tools.items.len);
    try std.testing.expectEqual(FileOp.read, trace.tools.items[0].file_op.?);
    try std.testing.expectEqualStrings(
        "[\"src/a.zig\"]",
        trace.tools.items[0].touched_paths_json.?,
    );
    try std.testing.expectEqual(FileOp.edit, trace.tools.items[1].file_op.?);
}

test "canonical empty fallback needs EOF and a bounded object check cannot mint metadata" {
    const allocator = std.testing.allocator;
    const path = "brain/40000000-0000-4000-8000-000000000004/" ++
        ".system_generated/logs/transcript_full.jsonl";
    const blank_array: [claude_parser.prefix_lines_max]u8 = @splat('\n');
    const blanks = &blank_array;
    const late = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"late\"}}";
    const Case = struct { bytes: []const u8, source: TraceSource };
    for ([_]Case{
        .{ .bytes = "", .source = .antigravity },
        .{ .bytes = blanks, .source = .antigravity },
        .{ .bytes = blanks ++ "\n[]\n{bad", .source = .antigravity },
        .{ .bytes = blanks ++ late, .source = .none },
        .{ .bytes = "bad\n" ++ blanks ++ late, .source = .none },
    }) |case| {
        var reader = std.Io.Reader.fixed(case.bytes);
        var prefix = try readSessionDiscoveryPrefixAlloc(allocator, path, &reader, 1024);
        defer prefix.deinit(allocator);
        var parsed = std.Io.Reader.fixed(prefix.parsed());
        const parse = parseSessionSummaryTraceReader;
        var summary = try parse(std.testing.io, allocator, path, &parsed, 0, .{
            .discovery_prefix = true,
            .discovery_prefix_exhausted = prefix.prefix_exhausted,
            .discovery_object_free_eof = prefix.object_free_eof,
        });
        defer summary.deinit(allocator);
        try std.testing.expectEqual(case.source, summary.source);
        try std.testing.expectEqual(case.source != .none, summary.session.session_id != null);
        try std.testing.expectEqual(case.source != .none, prefix.object_free_eof);
    }
    var oversized = std.Io.Reader.fixed(blanks ++ late);
    try std.testing.expectError(
        error.LineTooLong,
        readSessionDiscoveryPrefixAlloc(allocator, path, &oversized, blanks.len + late.len - 1),
    );
}

test "Codex summary fast path rejects duplicate JSON keys matching full parse" {
    const allocator = std.testing.allocator;
    const raw =
        "{\"type\":\"session_meta\",\"timestamp\":\"2026-12-19T10:00:00Z\"," ++
        "\"payload\":{\"id\":\"dup-1\",\"cwd\":\"/repo\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-19T10:00:01Z\"," ++
        "\"payload\":{\"type\":\"agent_message\",\"message\":\"a\",\"message\":\"b\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-19T10:00:02Z\"," ++
        "\"payload\":{\"type\":\"agent_message\",\"meta\":{\"x\":1,\"x\":2}}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-19T10:00:03Z\"," ++
        "\"payload\":{\"type\":\"task_complete\"}}\n";
    var full_r = std.Io.Reader.fixed(raw);
    var full = try parseSessionTraceReader(std.testing.io, allocator, "dup.jsonl", &full_r, 0, .{});
    defer full.deinit(allocator);
    var sum_r = std.Io.Reader.fixed(raw);
    var summary = try parseSessionSummaryTraceReader(
        std.testing.io,
        allocator,
        "dup.jsonl",
        &sum_r,
        0,
        .{},
    );
    defer summary.deinit(allocator);
    try std.testing.expectEqual(full.warnings.items.len, summary.warnings.items.len);
    try std.testing.expectEqual(@as(usize, 2), summary.warnings.items.len);
    try std.testing.expectEqual(full.session.turn_count, summary.session.turn_count);
    try std.testing.expectEqual(@as(i64, 0), summary.session.turn_count);
}

test "Codex injected marker requires the trailing for boundary" {
    const allocator = std.testing.allocator;
    const raw =
        "{\"type\":\"session_meta\",\"timestamp\":\"2026-12-19T10:00:00Z\"," ++
        "\"payload\":{\"id\":\"agents-1\",\"cwd\":\"/repo\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-19T10:00:01Z\"," ++
        "\"payload\":{\"type\":\"user_message\"," ++
        "\"message\":\"# AGENTS.md instructions for /repo\\n<INSTRUCTIONS>x</INSTRUCTIONS>\"}}\n" ++
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-19T10:00:02Z\"," ++
        "\"payload\":{\"type\":\"user_message\"," ++
        "\"message\":\"# AGENTS.md instructions.md review please\"}}\n";
    var full_r = std.Io.Reader.fixed(raw);
    var full = try parseSessionTraceReader(
        std.testing.io,
        allocator,
        "agents.jsonl",
        &full_r,
        0,
        .{},
    );
    defer full.deinit(allocator);
    var sum_r = std.Io.Reader.fixed(raw);
    var summary = try parseSessionSummaryTraceReader(
        std.testing.io,
        allocator,
        "agents.jsonl",
        &sum_r,
        0,
        .{},
    );
    defer summary.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 1), full.session.turn_count);
    try std.testing.expectEqual(@as(i64, 1), summary.session.turn_count);
    try std.testing.expectEqualStrings(
        "# AGENTS.md instructions.md review please",
        full.session.first_user_prompt.?,
    );
    try std.testing.expectEqualStrings(
        full.session.first_user_prompt.?,
        summary.session.first_user_prompt.?,
    );
}

test "paginated no-copy continuation fork attributes v2 spawns cleanly" {
    const source =
        \\{"timestamp":"2026-12-29T05:52:35Z","ordinal":15914,"type":"session_meta","payload":{"id":"child-pag","session_id":"child-pag","forked_from_id":"ancestor","forked_from_ordinal_exclusive":15914,"cli_version":"0.180.0","source":"cli","thread_source":"user","history_mode":"paginated","history_base":{"thread_id":"ancestor","end_ordinal_exclusive":15914,"end_byte_offset":38316522},"multi_agent_version":"v2"}}
        \\{"timestamp":"2026-12-29T05:52:36Z","ordinal":15915,"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}
        \\{"timestamp":"2026-12-29T05:52:37Z","ordinal":15916,"type":"response_item","payload":{"type":"reasoning","summary":[]}}
        \\{"timestamp":"2026-12-29T05:52:38Z","ordinal":15943,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"c1","arguments":"{}"}}
        \\{"timestamp":"2026-12-29T05:52:39Z","ordinal":15946,"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"{\"task_name\":\"/root/interaction_tests\"}"}}
        \\{"timestamp":"2026-12-29T05:52:40Z","ordinal":15974,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"c2","arguments":"{}"}}
        \\{"timestamp":"2026-12-29T05:52:41Z","ordinal":15977,"type":"response_item","payload":{"type":"function_call_output","call_id":"c2","output":"{\"task_name\":\"/root/interaction_archive\"}"}}
        \\{"timestamp":"2026-12-29T05:52:42Z","ordinal":15978,"type":"event_msg","payload":{"type":"agent_message","message":"done"}}
        \\{"timestamp":"2026-12-29T05:52:43Z","ordinal":15979,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1"}}
    ;
    for ([_]bool{ false, true }) |spaced| {
        var traces = try workerGraphTestTraces(source, spaced);
        defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
        for (&traces) |*trace| {
            try std.testing.expectEqual(@as(usize, 0), trace.warnings.items.len);
            try std.testing.expectEqual(
                @as(?u64, 15914),
                trace.session.subagent_history_start_ordinal,
            );
            try std.testing.expectEqualStrings("ancestor", trace.session.parent_session_id.?);
            try std.testing.expectEqualStrings("forked_from_id", trace.session.parent_relation.?);
            try std.testing.expectEqual(@as(i64, 2), trace.session.spawned_worker_count);
            try std.testing.expectEqual(@as(usize, 2), trace.graph_edges.items.len);
            try std.testing.expect(trace.graph_edges.items[0].worker_session_id == null);
            try std.testing.expectEqualStrings(
                "/root/interaction_tests",
                trace.graph_edges.items[0].agent_path.?,
            );
            try std.testing.expectEqualStrings(
                "/root/interaction_archive",
                trace.graph_edges.items[1].agent_path.?,
            );
        }
        try std.testing.expectEqual(@as(i64, 2), traces[0].turns.items[0].spawned_worker_count);
    }
}

test "paginated subagent fork with subagent_history_start_ordinal keeps copied-prefix rules" {
    const source =
        \\{"ordinal":0,"type":"session_meta","payload":{"id":"worker-fork","forked_from_id":"child-pag","subagent_history_start_ordinal":100,"history_mode":"paginated","parent_thread_id":"child-pag","multi_agent_version":"v2","source":{"subagent":{"thread_spawn":{"parent_thread_id":"child-pag","depth":1,"agent_path":"/root/placement","agent_nickname":"Pascal","agent_role":"worker"}}}}}
        \\{"ordinal":1,"type":"session_meta","payload":{"id":"child-pag","forked_from_id":"ancestor","forked_from_ordinal_exclusive":15914,"history_mode":"paginated","history_base":{"thread_id":"ancestor","end_ordinal_exclusive":15914,"end_byte_offset":38316522}}}
        \\{"ordinal":94,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"inherited-call","arguments":"{}"}}
        \\{"ordinal":95,"type":"response_item","payload":{"type":"function_call_output","call_id":"inherited-call","output":"{\"task_name\":\"/root/copied_worker\"}"}}
        \\{"ordinal":100,"type":"event_msg","payload":{"type":"task_started","turn_id":"own-turn"}}
        \\{"ordinal":105,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"own-call","arguments":"{}"}}
        \\{"ordinal":106,"type":"response_item","payload":{"type":"function_call_output","call_id":"own-call","output":"{\"task_name\":\"/root/nested_worker\"}"}}
    ;
    for ([_]bool{ false, true }) |spaced| {
        var traces = try workerGraphTestTraces(source, spaced);
        defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
        for (&traces) |*trace| {
            try std.testing.expectEqual(@as(usize, 0), trace.warnings.items.len);
            try std.testing.expectEqual(
                @as(?u64, 100),
                trace.session.subagent_history_start_ordinal,
            );
            try std.testing.expectEqual(@as(i64, 1), trace.session.spawned_worker_count);
            try std.testing.expectEqual(@as(usize, 2), trace.graph_edges.items.len);
            try std.testing.expectEqualStrings(
                "worker-fork",
                trace.graph_edges.items[0].worker_session_id.?,
            );
            try std.testing.expectEqualStrings(
                "/root/nested_worker",
                trace.graph_edges.items[1].agent_path.?,
            );
        }
    }
}

const bad_paginated_headers = [_][]const u8{
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p"}}
    ,
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"inline","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"p","end_ordinal_exclusive":100}}}
    ,
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"paginated","forked_from_ordinal_exclusive":100}}
    ,
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"paginated","history_base":{"thread_id":"p","end_ordinal_exclusive":100}}}
    ,
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"other","end_ordinal_exclusive":100}}}
    ,
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"p","end_ordinal_exclusive":101}}}
    ,
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"paginated","forked_from_ordinal_exclusive":-1,"history_base":{"thread_id":"p","end_ordinal_exclusive":-1}}}
    ,
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"p","end_ordinal_exclusive":100.5}}}
    ,
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"p","end_ordinal_exclusive":100,"end_byte_offset":-5}}}
    ,
    \\{"ordinal":0,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"p","end_ordinal_exclusive":100}}}
    ,
    \\{"type":"session_meta","payload":{"id":"c","forked_from_id":"p","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"p","end_ordinal_exclusive":100}}}
    ,
    \\{"ordinal":100,"type":"session_meta","payload":{"id":"c","forked_from_id":"p","subagent_history_start_ordinal":-1,"history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"p","end_ordinal_exclusive":100}}}
    ,
};

test "paginated boundary rejects conflicting, incomplete, and non-paginated headers" {
    const allocator = std.testing.allocator;
    const spawn_tail =
        \\{"ordinal":105,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"c1","arguments":"{}"}}
        \\{"ordinal":106,"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"{\"task_name\":\"/root/w\"}"}}
    ;
    for (bad_paginated_headers) |header| {
        const source = try std.mem.concat(allocator, u8, &.{ header, "\n", spawn_tail, "\n" });
        defer allocator.free(source);
        var traces = try workerGraphTestTraces(source, false);
        defer for (&traces) |*trace| trace.deinit(allocator);
        for (&traces) |*trace| {
            try std.testing.expectEqual(
                @as(?u64, null),
                trace.session.subagent_history_start_ordinal,
            );
            try std.testing.expectEqual(@as(i64, 0), trace.session.spawned_worker_count);
            try std.testing.expectEqual(@as(usize, 0), trace.graph_edges.items.len);
            try std.testing.expectEqual(@as(usize, 1), trace.warnings.items.len);
            try std.testing.expect(std.mem.containsAtLeast(
                u8,
                trace.warnings.items[0],
                1,
                "missing or invalid inherited-history boundary",
            ));
        }
    }
}

test "paginated no-copy fork warns on second session_meta and bad record ordinals" {
    const allocator = std.testing.allocator;
    const header =
        \\{"ordinal":100,"type":"session_meta","payload":{"id":"child","forked_from_id":"parent","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"parent","end_ordinal_exclusive":100,"end_byte_offset":4096}}}
    ;
    const Case = struct { body: []const u8, expected_warning: []const u8, expected_count: usize };
    const cases = [_]Case{
        .{
            .body =
            \\{"ordinal":101,"type":"session_meta","payload":{"id":"parent"}}
            ,
            .expected_warning = "conflicting later session_meta",
            .expected_count = 1,
        },
        .{
            .body =
            \\{"ordinal":1,"type":"session_meta","payload":{"id":"parent"}}
            ,
            .expected_warning = "conflicting later session_meta",
            .expected_count = 2,
        },
        .{
            .body =
            \\{"ordinal":101,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"c1","arguments":"{}"}}
            \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"{\"task_name\":\"/root/w\"}"}}
            ,
            .expected_warning = "missing or invalid rollout ordinal",
            .expected_count = 1,
        },
        .{
            .body =
            \\{"ordinal":101,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"c1","arguments":"{}"}}
            \\{"ordinal":50,"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"{\"task_name\":\"/root/w\"}"}}
            ,
            .expected_warning = "precedes paginated history boundary",
            .expected_count = 1,
        },
        .{
            .body =
            \\{"ordinal":50,"type":"response_item","payload":{"type":"reasoning","summary":[]}}
            ,
            .expected_warning = "precedes paginated history boundary",
            .expected_count = 1,
        },
        .{
            .body =
            \\{"type":"event_msg","payload":{"type":"agent_message","message":"hi"}}
            ,
            .expected_warning = "missing or invalid rollout ordinal",
            .expected_count = 1,
        },
    };
    for (cases) |case| {
        const source = try std.mem.concat(allocator, u8, &.{ header, "\n", case.body, "\n" });
        defer allocator.free(source);
        var traces = try workerGraphTestTraces(source, false);
        defer for (&traces) |*trace| trace.deinit(allocator);
        for (&traces) |*trace| {
            try std.testing.expectEqual(@as(i64, 0), trace.session.spawned_worker_count);
            try std.testing.expectEqual(@as(usize, 0), trace.graph_edges.items.len);
            try std.testing.expectEqual(case.expected_count, trace.warnings.items.len);
            try std.testing.expect(std.mem.containsAtLeast(
                u8,
                trace.warnings.items[0],
                1,
                case.expected_warning,
            ));
        }
    }
}

test "paginated no-copy forks expose history boundary on cumulative and record token events" {
    const allocator = std.testing.allocator;
    const cumulative =
        \\{"timestamp":"2026-12-29T05:52:35Z","ordinal":100,"type":"session_meta","payload":{"id":"pag-cum","forked_from_id":"ancestor","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"ancestor","end_ordinal_exclusive":100,"end_byte_offset":4096}}}
        \\{"timestamp":"2026-12-29T05:52:36Z","ordinal":101,"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":7,"cached_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":7},"last_token_usage":{"input_tokens":7,"cached_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":7}}}}
    ;
    var cum = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "pag-cum.jsonl",
        cumulative,
        0,
        .{ .include_token_events = true },
    );
    defer cum.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), cum.warnings.items.len);
    try std.testing.expectEqual(@as(?u64, 100), cum.session.subagent_history_start_ordinal);
    try std.testing.expectEqual(@as(usize, 1), cum.token_events.items.len);
    try std.testing.expectEqual(@as(?u64, 101), cum.token_events.items[0].persisted_ordinal);
    try std.testing.expect(cum.token_events.items[0].usage_model == null);

    const per_request =
        \\{"timestamp":"2026-12-29T05:52:35Z","ordinal":100,"type":"session_meta","payload":{"id":"pag-req","forked_from_id":"ancestor","history_mode":"paginated","forked_from_ordinal_exclusive":100,"history_base":{"thread_id":"ancestor","end_ordinal_exclusive":100,"end_byte_offset":4096}}}
        \\{"timestamp":"2026-12-29T05:52:36Z","ordinal":101,"type":"token_usage_record","payload":{"thread_id":"pag-req","turn_id":"t1","session_id":"pag-req","response_id":"r1","usage":{"input_tokens":30,"cached_input_tokens":20,"cache_write_input_tokens":0,"output_tokens":5,"reasoning_output_tokens":1,"total_tokens":35}}}
        \\{"timestamp":"2026-12-29T05:52:37Z","ordinal":102,"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30,"cached_input_tokens":20,"output_tokens":5,"reasoning_output_tokens":1,"total_tokens":35},"last_token_usage":{"input_tokens":30,"cached_input_tokens":20,"output_tokens":5,"reasoning_output_tokens":1,"total_tokens":35}}}}
    ;
    var req = try parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "pag-req.jsonl",
        per_request,
        0,
        .{ .include_token_events = true },
    );
    defer req.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), req.warnings.items.len);
    try std.testing.expectEqual(@as(?u64, 100), req.session.subagent_history_start_ordinal);
    try std.testing.expectEqual(@as(usize, 1), req.token_events.items.len);
    try std.testing.expectEqualStrings("per-request", req.token_events.items[0].usage_model.?);
    try std.testing.expectEqualStrings("here", req.token_events.items[0].request_record.?);
    try std.testing.expectEqual(@as(?u64, 101), req.token_events.items[0].persisted_ordinal);
}

test "Codex task_complete error payloads map to error turn status, reason, and text" {
    const source =
        \\{"timestamp":"2026-12-28T21:52:35Z","ordinal":0,"type":"session_meta","payload":{"id":"err-s"}}
        \\{"timestamp":"2026-12-28T21:52:36Z","ordinal":1,"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}
        \\{"timestamp":"2026-12-28T21:52:37Z","ordinal":2,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":null,"error":{"message":"Content flagged.","codex_error_info":"cyber_policy"}}}
        \\{"timestamp":"2026-12-28T21:52:38Z","ordinal":3,"type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}
        \\{"timestamp":"2026-12-28T21:52:39Z","ordinal":4,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t2","last_agent_message":null,"error":{"message":"status 401","codex_error_info":{"http_connection_failed":{"http_status_code":401}}}}}
        \\{"timestamp":"2026-12-28T21:52:40Z","ordinal":5,"type":"event_msg","payload":{"type":"task_started","turn_id":"t3"}}
        \\{"timestamp":"2026-12-28T21:52:41Z","ordinal":6,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t3","last_agent_message":null,"error":{"codex_error_info":"usage_limit_exceeded"}}}
        \\{"timestamp":"2026-12-28T21:52:42Z","ordinal":7,"type":"event_msg","payload":{"type":"task_started","turn_id":"t4"}}
        \\{"timestamp":"2026-12-28T21:52:43Z","ordinal":8,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t4","last_agent_message":"ok","error":null}}
        \\{"timestamp":"2026-12-28T21:52:44Z","ordinal":9,"type":"event_msg","payload":{"type":"task_started","turn_id":"t5"}}
        \\{"timestamp":"2026-12-28T21:52:45Z","ordinal":10,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t5","last_agent_message":null,"error":{}}}
    ;
    var traces = try workerGraphTestTraces(source, false);
    defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
    try expectSameSessionFacts(traces[0].session, traces[1].session);
    for (&traces) |*trace| {
        try std.testing.expectEqual(@as(usize, 0), trace.warnings.items.len);
        try std.testing.expectEqual(@as(i64, 5), trace.session.turn_count);
        try std.testing.expectEqualStrings("task_complete_error", trace.session.status_reason.?);
    }
    const turns = traces[0].turns.items;
    try std.testing.expectEqual(TurnStatus.@"error", turns[0].status);
    try std.testing.expectEqualStrings("task_complete_error", turns[0].status_reason.?);
    try std.testing.expectEqualStrings("cyber_policy: Content flagged.", turns[0].@"error".?);
    try std.testing.expectEqual(TurnStatus.@"error", turns[1].status);
    try std.testing.expectEqualStrings("http_connection_failed: status 401", turns[1].@"error".?);
    try std.testing.expectEqual(TurnStatus.@"error", turns[2].status);
    try std.testing.expectEqualStrings("usage_limit_exceeded", turns[2].@"error".?);
    try std.testing.expectEqual(TurnStatus.complete, turns[3].status);
    try std.testing.expectEqualStrings("task_complete", turns[3].status_reason.?);
    try std.testing.expect(turns[3].@"error" == null);
    try std.testing.expectEqual(TurnStatus.@"error", turns[4].status);
    try std.testing.expectEqualStrings("error", turns[4].@"error".?);
}

test "Codex task_complete benign non-errors and string errors stay distinct" {
    const source =
        \\{"type":"session_meta","payload":{"id":"err-edge"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}
        \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":false}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}
        \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t2","error":""}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t3"}}
        \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t3","error":"plain boom"}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t4"}}
        \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t4","error":{"message":"msg only","codex_error_info":{"a":1,"b":2}}}}
        \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t5"}}
        \\{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t5","last_agent_message":"ok"}}
    ;
    var traces = try workerGraphTestTraces(source, false);
    defer for (&traces) |*trace| trace.deinit(std.testing.allocator);
    try expectSameSessionFacts(traces[0].session, traces[1].session);
    for (&traces) |*trace| {
        try std.testing.expectEqualStrings("task_complete", trace.session.status_reason.?);
    }
    const turns = traces[0].turns.items;
    try std.testing.expectEqual(TurnStatus.complete, turns[0].status);
    try std.testing.expect(turns[0].@"error" == null);
    try std.testing.expectEqual(TurnStatus.complete, turns[1].status);
    try std.testing.expect(turns[1].@"error" == null);
    try std.testing.expectEqual(TurnStatus.@"error", turns[2].status);
    try std.testing.expectEqualStrings("plain boom", turns[2].@"error".?);
    try std.testing.expectEqual(TurnStatus.@"error", turns[3].status);
    try std.testing.expectEqualStrings("msg only", turns[3].@"error".?);
    try std.testing.expectEqual(TurnStatus.complete, turns[4].status);
}
