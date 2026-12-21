const std = @import("std");
const antigravity_parser = @import("antigravity_parser.zig");
const core = @import("root.zig");
const usage = @import("claude_usage.zig");

const CanonicalSessionTrace = core.CanonicalSessionTrace;
const TraceOccurrence = core.TraceOccurrence;
const TraceParseOptions = core.TraceParseOptions;
pub const Quantity = usage.Quantity;
pub const QuantityState = usage.QuantityState;

pub const prefix_lines_max: usize = 256;
pub const prefix_bytes_max: usize = 4 * 1024 * 1024;

pub fn withinPrefix(line: usize, end_offset: usize) bool {
    return line == 1 or seedsPrefix(line, end_offset);
}

pub fn seedsPrefix(line: usize, end_offset: usize) bool {
    return line <= prefix_lines_max and end_offset <= prefix_bytes_max;
}

pub const sidecar_bytes_max: usize = 64 * 1024;
pub const request_record_version_min = Version{ .major = 2, .minor = 1, .patch = 319 };
pub const adapter_id = "claude-code-transcript-jsonl/v1";

pub const Signature = enum { neutral, codex, pi, claude, antigravity };

const conversation_types = [_][]const u8{ "user", "assistant", "system", "attachment" };

const session_metadata_types = [_][]const u8{
    "api-request",     "api-request-blob", "api-request-shape", "session-owner",
    "atis-latch",      "last-prompt",      "mode",              "permission-mode",
    "queue-operation", "agent-name",       "tools-used",        "pr-link",
    "cost-state",      "worktree-state",   "relocated",
};

const re_query_prefixes = [_][]const u8{
    "Output token limit hit",
    "Your response was cut off because it exceeded the output token limit",
    "[structured-output-enforce]",
};

const visible_origins = [_][]const u8{ "human", "user", "sdk", "peer" };

pub fn signature(root: std.json.ObjectMap, line_number: usize) Signature {
    if (line_number == 1 and isPiHeader(root)) return .pi;
    if (antigravity_parser.isAntigravitySignature(root)) return .antigravity;
    if (isClaudeSignature(root)) return .claude;
    if (core.isCodexModeledRecord(root)) return .codex;
    return .neutral;
}

pub fn isPiHeader(root: std.json.ObjectMap) bool {
    return eql(stringField(root, "type"), "session") and stringField(root, "id") != null;
}

pub fn isClaudeSignature(root: std.json.ObjectMap) bool {
    const entry_type = stringField(root, "type") orelse return false;
    if (oneOf(entry_type, &conversation_types)) {
        return stringField(root, "uuid") != null and stringField(root, "sessionId") != null;
    }
    if (std.mem.eql(u8, entry_type, "summary")) return stringField(root, "leafUuid") != null;
    if (oneOf(entry_type, &.{ "file-history-snapshot", "file-history-delta" })) {
        return stringField(root, "messageId") != null;
    }
    const field: []const u8 = if (std.mem.eql(u8, entry_type, "custom-title"))
        "customTitle"
    else if (std.mem.eql(u8, entry_type, "ai-title"))
        "aiTitle"
    else if (std.mem.eql(u8, entry_type, "continued-in"))
        "continuedInSessionId"
    else if (oneOf(entry_type, &session_metadata_types))
        "sessionId"
    else
        return false;
    if (stringField(root, field) == null) return false;
    if (std.mem.eql(u8, entry_type, "api-request") and root.get("id") == null) return false;
    return std.mem.eql(u8, field, "sessionId") or stringField(root, "sessionId") != null;
}

pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    pub fn parse(text: []const u8) ?Version {
        var parts = std.mem.splitScalar(u8, text, '.');
        const major = parseNumber(parts.next() orelse return null) orelse return null;
        const minor = parseNumber(parts.next() orelse return null) orelse return null;
        const patch = parseNumber(parts.next() orelse return null) orelse return null;
        if (parts.next() != null) return null;
        return .{ .major = major, .minor = minor, .patch = patch };
    }

    fn parseNumber(text: []const u8) ?u32 {
        if (text.len == 0) return null;
        for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
        return std.fmt.parseUnsigned(u32, text, 10) catch null;
    }

    pub fn atLeast(self: Version, other: Version) bool {
        if (self.major != other.major) return self.major > other.major;
        if (self.minor != other.minor) return self.minor > other.minor;
        return self.patch >= other.patch;
    }
};

pub fn recordsRequests(version: ?[]const u8) bool {
    const text = version orelse return false;
    const parsed = Version.parse(text) orelse return false;
    return parsed.atLeast(request_record_version_min);
}

pub const Kind = enum {
    user,
    assistant,
    system,
    attachment,
    api_request,
    custom_title,
    ai_title,
    continued_in,
    summary,
    other,

    fn fromType(entry_type: ?[]const u8) Kind {
        const text = entry_type orelse return .other;
        if (std.mem.eql(u8, text, "api-request")) return .api_request;
        if (std.mem.eql(u8, text, "custom-title")) return .custom_title;
        if (std.mem.eql(u8, text, "ai-title")) return .ai_title;
        if (std.mem.eql(u8, text, "continued-in")) return .continued_in;
        const wire_kinds = [_]Kind{ .user, .assistant, .system, .attachment, .summary };
        for (wire_kinds) |kind| {
            if (std.mem.eql(u8, text, @tagName(kind))) return kind;
        }
        return .other;
    }

    pub fn isConversation(self: Kind) bool {
        return switch (self) {
            .user, .assistant, .system, .attachment => true,
            else => false,
        };
    }

    fn modeledPayload(self: Kind) bool {
        return switch (self) {
            .user, .assistant, .system, .attachment => true,
            .summary, .custom_title, .ai_title, .continued_in => true,
            .api_request, .other => false,
        };
    }
};

pub const Text = union(enum) {
    absent,
    malformed,
    value: []const u8,

    fn read(root: std.json.ObjectMap, key: []const u8) Text {
        const raw = root.get(key) orelse return .absent;
        return switch (raw) {
            .string => |text| if (text.len == 0) .malformed else .{ .value = text },
            else => .malformed,
        };
    }

    pub fn present(self: Text) ?[]const u8 {
        return switch (self) {
            .value => |text| text,
            else => null,
        };
    }
};

pub const StopReason = union(enum) {
    absent,
    null_value,
    malformed,
    value: []const u8,

    fn read(message: std.json.ObjectMap) StopReason {
        const raw = message.get("stop_reason") orelse return .absent;
        return switch (raw) {
            .null => .null_value,
            .string => |text| if (text.len == 0) .malformed else .{ .value = text },
            else => .malformed,
        };
    }

    pub fn recorded(self: StopReason) ?[]const u8 {
        return switch (self) {
            .value => |text| text,
            else => null,
        };
    }
};

pub const BlockKind = enum { text, tool_use, other };

pub const Block = struct {
    kind: BlockKind,
    identity: [16]u8 = @splat(0),
    text: []const u8 = "",
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    input_json: ?[]const u8 = null,
    command: ?[]const u8 = null,
    agent_role: ?[]const u8 = null,
    agent_nickname: ?[]const u8 = null,
    model: ?[]const u8 = null,
};

pub const OutputPart = struct {
    pointer: []const u8,
    text: []const u8,
};

const NoProcessResult = struct {};
const no_process_results: []const NoProcessResult = &.{};

pub const ResultBlock = struct {
    call_id: []const u8,
    is_error: bool,
    text: []const u8,
    first_text: ?[]const u8,
    parts: []const OutputPart,
    has_parts: bool = false,
    ends_turn: bool,
    spawned_agent: ?[]const u8 = null,
    worker_status: ?[]const u8 = null,
    resolved_model: ?[]const u8 = null,
};

pub const Record = struct {
    line: usize,
    end_offset: usize,
    content_digest: [16]u8 = @splat(0),
    occurrence: ?usize = null,
    kind: Kind,
    timestamp: ?[]const u8 = null,
    uuid: ?[]const u8 = null,
    parent: ?[]const u8 = null,
    logical_parent: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    git_branch: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    agent_id: ?[]const u8 = null,
    version: ?[]const u8 = null,
    sidechain: bool = false,
    meta: bool = false,
    subtype: ?[]const u8 = null,
    text: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    tool_result: bool = false,
    compact_summary: bool = false,
    interruption: bool = false,
    synthetic: bool = false,
    api_error: bool = false,
    model: ?[]const u8 = null,
    service_tier: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    message_id: Text = .absent,
    request_ref: Text = .absent,
    stop: StopReason = .absent,
    block_index: ?i64 = null,
    blocks: []const Block = &.{},
    quantity: Quantity = .{},
    duration_ms: ?i64 = null,
    preserved: ?[]const []const u8 = null,
    call_ref: ?[]const u8 = null,
    attachment_type: ?[]const u8 = null,
    results: []const ResultBlock = &.{},
    request_id: Text = .absent,
    title: ?[]const u8 = null,

    pub fn isModelResponse(self: Record) bool {
        return self.kind == .assistant and !self.synthetic;
    }

    pub fn isReply(self: Record) bool {
        return self.isModelResponse() or self.api_error or self.interruption;
    }

    pub fn isInput(self: Record) bool {
        if (self.kind != .user) return false;
        if (self.tool_result or self.compact_summary or self.interruption) return false;
        return !self.meta or self.origin != null;
    }

    pub fn isReQueryPrompt(self: Record) bool {
        if (self.kind != .user or !self.meta or self.origin != null) return false;
        const text = self.text orelse return false;
        for (re_query_prefixes) |prefix| {
            if (std.mem.startsWith(u8, text, prefix)) return true;
        }
        return false;
    }

    pub fn isRetryNotice(self: Record) bool {
        return self.kind == .system and eql(self.subtype, "api_error");
    }

    pub fn isTurnDuration(self: Record) bool {
        return self.kind == .system and eql(self.subtype, "turn_duration");
    }

    pub fn isCompactBoundary(self: Record) bool {
        return self.kind == .system and eql(self.subtype, "compact_boundary");
    }

    pub fn hasText(self: Record) bool {
        for (self.blocks) |block| if (block.kind == .text) return true;
        return false;
    }

    pub fn visibleOrigin(self: Record) bool {
        const origin = self.origin orelse return true;
        return oneOf(origin, &visible_origins);
    }

    fn humanPrompt(self: Record) ?[]const u8 {
        if (eql(self.origin, "peer")) return null;
        return self.visibleMessage();
    }

    fn visibleMessage(self: Record) ?[]const u8 {
        if (!self.visibleOrigin()) return null;
        const text = self.text orelse return null;
        if (isCommandWrapperText(text)) return null;
        return text;
    }
};

fn isCommandWrapperText(text: []const u8) bool {
    const body = std.mem.trimStart(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, body, "<local-command-stdout>") or
        std.mem.startsWith(u8, body, "<local-command-caveat>")) return true;
    if (!std.mem.startsWith(u8, body, "<command-name>") and
        !std.mem.startsWith(u8, body, "<command-message>")) return false;
    const tag = "<command-args>";
    const start = std.mem.indexOf(u8, body, tag) orelse return true;
    const args = body[start + tag.len ..];
    const end = std.mem.indexOf(u8, args, "</command-args>") orelse return true;
    return std.mem.trim(u8, args[0..end], " \t\r\n").len == 0;
}

pub const Extractor = struct {
    arena: std.mem.Allocator,
    summary: bool = false,
    include_tool_output_parts: bool = true,
    include_message_bodies: bool = true,

    pub fn record(
        self: Extractor,
        root: std.json.ObjectMap,
        line_number: usize,
        end_offset: usize,
    ) !Record {
        const entry_type = stringField(root, "type");
        var result = Record{
            .line = line_number,
            .end_offset = end_offset,
            .kind = Kind.fromType(entry_type),
        };
        result.timestamp = try self.dup(stringField(root, "timestamp"));
        result.session_id = try self.dup(stringField(root, "sessionId"));
        result.agent_id = try self.dup(stringField(root, "agentId"));
        if (result.kind.isConversation()) try self.conversation(&result, root);
        switch (result.kind) {
            .user => try self.user(&result, root),
            .assistant => try self.assistant(&result, root),
            .system => try self.system(&result, root),
            .attachment => try self.attachment(&result, root),
            .api_request => result.request_id = try self.dupText(Text.read(root, "id")),
            .custom_title => result.title = try self.dup(stringField(root, "customTitle")),
            .ai_title => result.title = try self.dup(stringField(root, "aiTitle")),
            .summary => result.text = try self.dup(stringField(root, "summary")),
            else => {},
        }
        return result;
    }

    fn conversation(self: Extractor, result: *Record, root: std.json.ObjectMap) !void {
        result.uuid = try self.dup(stringField(root, "uuid"));
        result.parent = try self.dup(stringField(root, "parentUuid"));
        result.logical_parent = try self.dup(stringField(root, "logicalParentUuid"));
        result.cwd = try self.dup(stringField(root, "cwd"));
        result.git_branch = try self.dup(stringField(root, "gitBranch"));
        result.version = try self.dup(stringField(root, "version"));
        result.sidechain = boolField(root, "isSidechain") orelse false;
        result.meta = boolField(root, "isMeta") orelse false;
        result.subtype = try self.dup(stringField(root, "subtype"));
    }

    fn user(self: Extractor, result: *Record, root: std.json.ObjectMap) !void {
        result.origin = try self.dup(stringField(root, "turnOrigin"));
        result.compact_summary = boolField(root, "isCompactSummary") orelse false;
        const message = objectField(root, "message") orelse return;
        result.text = try self.messageText(message);
        if (result.text) |text| {
            result.interruption = std.mem.startsWith(u8, text, "[Request interrupted");
        }
        const content = valueArray(message.get("content") orelse return) orelse return;
        var results: std.ArrayList(ResultBlock) = .empty;
        var published: usize = 0;
        for (content.items) |item| {
            const block = valueObject(item) orelse continue;
            if (!isPublishedBlock(block)) continue;
            defer published += 1;
            if (!eql(stringField(block, "type"), "tool_result")) continue;
            result.tool_result = true;
            const call_id = stringField(block, "tool_use_id") orelse continue;
            try results.append(self.arena, try self.resultBlock(root, block, call_id, published));
        }
        if (results.items.len == 1) try self.spawnResult(&results.items[0], root);
        result.results = results.items;
    }

    fn resultBlock(
        self: Extractor,
        root: std.json.ObjectMap,
        block: std.json.ObjectMap,
        call_id: []const u8,
        index: usize,
    ) !ResultBlock {
        const is_error = boolField(block, "is_error") orelse false;
        const mcp_end = mcpEndsTurn(root);
        const flagged = boolField(root, "toolEndsTurn") orelse false;
        if (self.summary) {
            return .{
                .call_id = try self.arena.dupe(u8, call_id),
                .is_error = is_error,
                .text = "",
                .first_text = null,
                .parts = &.{},
                .has_parts = false,
                .ends_turn = !is_error and (flagged or mcp_end),
            };
        }
        var parts: std.ArrayList(OutputPart) = .empty;
        var text: std.ArrayList(u8) = .empty;
        var first_text: ?[]const u8 = null;
        var has_parts = false;
        if (block.get("content")) |content| switch (content) {
            .string => |value| {
                try text.appendSlice(self.arena, value);
                first_text = value;
                has_parts = true;
                if (self.include_tool_output_parts) {
                    try parts.append(self.arena, try self.pointer(index, null, value));
                }
            },
            .array => |items| {
                var published: usize = 0;
                for (items.items) |item| {
                    const part = valueObject(item) orelse continue;
                    if (!eql(stringField(part, "type"), "text")) continue;
                    defer published += 1;
                    const value = stringField(part, "text") orelse continue;
                    if (first_text == null) {
                        first_text = value;
                    } else {
                        try text.append(self.arena, '\n');
                    }
                    try text.appendSlice(self.arena, value);
                    has_parts = true;
                    if (self.include_tool_output_parts) {
                        try parts.append(self.arena, try self.pointer(index, published, value));
                    }
                }
            },
            else => {},
        };
        return .{
            .call_id = try self.arena.dupe(u8, call_id),
            .is_error = is_error,
            .text = text.items,
            .first_text = try self.dup(first_text),
            .parts = parts.items,
            .has_parts = has_parts,
            .ends_turn = !is_error and (flagged or mcp_end),
        };
    }

    fn pointer(self: Extractor, index: usize, part: ?usize, text: []const u8) !OutputPart {
        const path = if (part) |value|
            try std.fmt.allocPrint(self.arena, "/message/content/{d}/content/{d}/text", .{
                index, value,
            })
        else
            try std.fmt.allocPrint(self.arena, "/message/content/{d}/content", .{index});
        return .{ .pointer = path, .text = try self.arena.dupe(u8, text) };
    }

    fn spawnResult(self: Extractor, result: *ResultBlock, root: std.json.ObjectMap) !void {
        const detail = objectField(root, "toolUseResult") orelse return;
        result.spawned_agent = try self.dup(stringField(detail, "agentId"));
        result.worker_status = try self.dup(stringField(detail, "status"));
        result.resolved_model = try self.dup(stringField(detail, "resolvedModel"));
    }

    fn assistant(self: Extractor, result: *Record, root: std.json.ObjectMap) !void {
        result.effort = try self.dup(stringField(root, "effort"));
        result.request_ref = try self.dupText(Text.read(root, "requestRef"));
        result.block_index = if (root.get("apiBlockIndex")) |value| switch (value) {
            .integer => |index| index,
            else => null,
        } else null;
        const message = objectField(root, "message") orelse return;
        const model = stringField(message, "model");
        result.synthetic = eql(model, "<synthetic>");
        result.api_error = result.synthetic and (boolField(root, "isApiErrorMessage") orelse false);
        result.model = try self.dup(model);
        result.message_id = try self.dupText(Text.read(message, "id"));
        result.stop = StopReason.read(message);
        if (result.stop == .value) {
            result.stop = .{ .value = try self.arena.dupe(u8, result.stop.value) };
        }
        if (objectField(message, "usage")) |raw_usage| {
            result.service_tier = try self.dup(stringField(raw_usage, "service_tier"));
        }
        result.quantity = usage.read(message);
        if (!self.summary or result.api_error) {
            result.text = try self.messageText(message);
        }
        const need_identity = !self.summary and self.include_message_bodies and
            result.block_index != null;
        result.blocks = try self.blocks(message, need_identity);
    }

    fn blocks(
        self: Extractor,
        message: std.json.ObjectMap,
        need_identity: bool,
    ) ![]const Block {
        const content = valueArray(message.get("content") orelse return &.{}) orelse return &.{};
        var result: std.ArrayList(Block) = .empty;
        try result.ensureTotalCapacity(self.arena, content.items.len);
        for (content.items) |item| {
            const identity = if (need_identity)
                try blockIdentity(self.arena, item)
            else
                @as([16]u8, @splat(0));
            const block = valueObject(item) orelse {
                result.appendAssumeCapacity(.{ .kind = .other, .identity = identity });
                continue;
            };
            const block_type = stringField(block, "type") orelse "";
            if (std.mem.eql(u8, block_type, "text")) {
                const owned = if (self.summary or !self.include_message_bodies)
                    ""
                else
                    try self.arena.dupe(u8, stringField(block, "text") orelse "");
                result.appendAssumeCapacity(.{
                    .kind = .text,
                    .text = owned,
                    .identity = identity,
                });
            } else if (std.mem.eql(u8, block_type, "tool_use")) {
                var tool = try self.toolUse(block);
                tool.identity = identity;
                result.appendAssumeCapacity(tool);
            } else {
                result.appendAssumeCapacity(.{ .kind = .other, .identity = identity });
            }
        }
        return result.items;
    }

    fn toolUse(self: Extractor, block: std.json.ObjectMap) !Block {
        var result = Block{
            .kind = .tool_use,
            .call_id = try self.dup(stringField(block, "id")),
            .name = try self.dup(stringField(block, "name")),
        };
        const input = block.get("input") orelse return result;
        if (!self.summary) {
            result.input_json = try std.json.Stringify.valueAlloc(self.arena, input, .{});
        }
        const object = valueObject(input) orelse return result;
        if (!self.summary) {
            result.command = try self.dup(stringField(object, "command"));
            result.agent_role = try self.dup(stringField(object, "subagent_type"));
            result.agent_nickname = try self.dup(stringField(object, "description"));
            result.model = try self.dup(stringField(object, "model"));
        }
        return result;
    }

    fn system(self: Extractor, result: *Record, root: std.json.ObjectMap) !void {
        result.duration_ms = integerField(root, "durationMs");
        const metadata = objectField(root, "compactMetadata") orelse return;
        const preserved = objectField(metadata, "preservedMessages") orelse return;
        const uuids = valueArray(preserved.get("uuids") orelse return) orelse return;
        var list: std.ArrayList([]const u8) = .empty;
        for (uuids.items) |item| switch (item) {
            .string => |text| try list.append(self.arena, try self.arena.dupe(u8, text)),
            else => {},
        };
        result.preserved = list.items;
    }

    fn attachment(self: Extractor, result: *Record, root: std.json.ObjectMap) !void {
        const detail = objectField(root, "attachment") orelse return;
        result.attachment_type = try self.dup(stringField(detail, "type"));
        if (eql(result.attachment_type, "structured_output")) {
            result.call_ref = try self.dup(stringField(detail, "toolUseID"));
        }
    }

    fn messageText(self: Extractor, message: std.json.ObjectMap) !?[]const u8 {
        const content = message.get("content") orelse return null;
        switch (content) {
            .string => |text| return try self.arena.dupe(u8, text),
            .array => |items| {
                var text: std.ArrayList(u8) = .empty;
                var found = false;
                for (items.items) |item| {
                    const block = valueObject(item) orelse continue;
                    if (!eql(stringField(block, "type"), "text")) continue;
                    const value = stringField(block, "text") orelse continue;
                    try text.appendSlice(self.arena, value);
                    found = true;
                }
                return if (found) text.items else null;
            },
            else => return null,
        }
    }

    fn dup(self: Extractor, value: ?[]const u8) !?[]const u8 {
        return if (value) |text| try self.arena.dupe(u8, text) else null;
    }

    fn dupText(self: Extractor, value: Text) !Text {
        return switch (value) {
            .value => |text| .{ .value = try self.arena.dupe(u8, text) },
            else => value,
        };
    }
};

fn mcpEndsTurn(root: std.json.ObjectMap) bool {
    const mcp = objectField(root, "mcpMeta") orelse return false;
    const meta = objectField(mcp, "_meta") orelse return false;
    return boolField(meta, "claude/endTurn") orelse false;
}

pub fn payloadJsonAlloc(
    allocator: std.mem.Allocator,
    root: std.json.ObjectMap,
) !?[]u8 {
    const kind = Kind.fromType(stringField(root, "type"));
    if (!kind.modeledPayload()) return null;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var projected: std.json.ObjectMap = .empty;
    const fields: []const []const u8 = switch (kind) {
        .summary => &.{ "type", "summary", "leafUuid" },
        .custom_title => &.{ "type", "customTitle", "sessionId" },
        .ai_title => &.{ "type", "aiTitle", "sessionId" },
        .continued_in => &.{ "type", "continuedInSessionId", "sessionId", "timestamp" },
        else => &conversation_payload_fields,
    };
    for (fields) |field| {
        if (root.get(field)) |value| try projected.put(arena, field, value);
    }
    if (kind.isConversation()) try projectConversation(arena, root, &projected);
    return try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = projected }, .{});
}

const conversation_payload_fields = [_][]const u8{
    "type",                    "uuid",        "parentUuid",       "logicalParentUuid",
    "sessionId",               "timestamp",   "cwd",              "gitBranch",
    "version",                 "isSidechain", "isMeta",           "agentId",
    "subtype",                 "turnOrigin",  "isCompactSummary", "isApiErrorMessage",
    "requestId",               "requestRef",  "apiBlockIndex",    "effort",
    "toolEndsTurn",            "durationMs",  "retryAttempt",     "maxRetries",
    "sourceToolAssistantUUID",
};

fn projectConversation(
    arena: std.mem.Allocator,
    root: std.json.ObjectMap,
    projected: *std.json.ObjectMap,
) !void {
    if (objectField(root, "attachment")) |detail| {
        const attachment = try projectFields(arena, detail, &.{ "type", "toolUseID" });
        try projected.put(arena, "attachment", .{ .object = attachment });
    }
    const message = objectField(root, "message") orelse return;
    const message_fields = [_][]const u8{ "role", "model", "id", "stop_reason" };
    var public_message = try projectFields(arena, message, &message_fields);
    if (objectField(message, "usage")) |raw_usage| {
        try public_message.put(arena, "usage", .{ .object = try projectUsage(arena, raw_usage) });
    }
    if (message.get("content")) |content| switch (content) {
        .string => try public_message.put(arena, "content", content),
        .array => |items| {
            var public_items = std.json.Array.init(arena);
            for (items.items) |item| {
                const block = valueObject(item) orelse continue;
                const public_block = try projectBlock(arena, block) orelse continue;
                try public_items.append(.{ .object = public_block });
            }
            try public_message.put(arena, "content", .{ .array = public_items });
        },
        else => {},
    };
    try projected.put(arena, "message", .{ .object = public_message });
}

const usage_counter_fields = [_][]const u8{
    "input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens",
};

fn projectUsage(arena: std.mem.Allocator, raw_usage: std.json.ObjectMap) !std.json.ObjectMap {
    const fields = usage_counter_fields ++ .{"service_tier"};
    var public_usage = try projectFields(arena, raw_usage, &fields);
    if (objectField(raw_usage, "output_tokens_details")) |details| {
        const public_details = try projectFields(arena, details, &.{"thinking_tokens"});
        try public_usage.put(arena, "output_tokens_details", .{ .object = public_details });
    }
    const iterations = valueArray(raw_usage.get("iterations") orelse return public_usage) orelse
        return public_usage;
    var public_iterations = std.json.Array.init(arena);
    for (iterations.items) |item| {
        const entry = valueObject(item) orelse continue;
        const entry_fields = usage_counter_fields ++ .{"type"};
        const public_entry = try projectFields(arena, entry, &entry_fields);
        try public_iterations.append(.{ .object = public_entry });
    }
    try public_usage.put(arena, "iterations", .{ .array = public_iterations });
    return public_usage;
}

fn isPublishedBlock(block: std.json.ObjectMap) bool {
    const block_type = stringField(block, "type") orelse return false;
    return oneOf(block_type, &.{ "text", "tool_use", "tool_result" });
}

fn projectBlock(arena: std.mem.Allocator, block: std.json.ObjectMap) !?std.json.ObjectMap {
    if (!isPublishedBlock(block)) return null;
    const block_type = stringField(block, "type").?;
    if (std.mem.eql(u8, block_type, "text")) {
        return try projectFields(arena, block, &.{ "type", "text" });
    }
    if (std.mem.eql(u8, block_type, "tool_use")) {
        return try projectFields(arena, block, &.{ "type", "id", "name", "input" });
    }
    var result = try projectFields(arena, block, &.{ "type", "tool_use_id", "is_error" });
    if (block.get("content")) |content| switch (content) {
        .string => try result.put(arena, "content", content),
        .array => |parts| {
            var public_parts = std.json.Array.init(arena);
            for (parts.items) |part| {
                const object = valueObject(part) orelse continue;
                if (!eql(stringField(object, "type"), "text")) continue;
                const text_part = try projectFields(arena, object, &.{ "type", "text" });
                try public_parts.append(.{ .object = text_part });
            }
            try result.put(arena, "content", .{ .array = public_parts });
        },
        else => {},
    };
    return result;
}

fn projectFields(
    arena: std.mem.Allocator,
    source: std.json.ObjectMap,
    fields: []const []const u8,
) !std.json.ObjectMap {
    var projected: std.json.ObjectMap = .empty;
    for (fields) |field| {
        if (source.get(field)) |value| try projected.put(arena, field, value);
    }
    return projected;
}

pub fn eql(value: ?[]const u8, expected: []const u8) bool {
    return if (value) |text| std.mem.eql(u8, text, expected) else false;
}

pub fn oneOf(value: []const u8, allowed: []const []const u8) bool {
    for (allowed) |candidate| if (std.mem.eql(u8, value, candidate)) return true;
    return false;
}

pub fn stringField(root: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (root.get(key) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

pub fn objectField(root: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    return valueObject(root.get(key) orelse return null);
}

pub fn valueObject(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

pub fn valueArray(value: std.json.Value) ?std.json.Array {
    return switch (value) {
        .array => |array| array,
        else => null,
    };
}

pub fn boolField(root: std.json.ObjectMap, key: []const u8) ?bool {
    return switch (root.get(key) orelse return null) {
        .bool => |flag| flag,
        else => null,
    };
}

pub fn integerField(root: std.json.ObjectMap, key: []const u8) ?i64 {
    return switch (root.get(key) orelse return null) {
        .integer => |value| value,
        else => null,
    };
}

const turns_mod = @import("claude_turns.zig");
const tokens_mod = @import("claude_tokens.zig");

pub const SidecarState = enum { absent, unreadable, parsed };

pub const Discovery = struct {
    sidecar: ?SidecarState = null,
    sidecar_digest: [71]u8 = empty_digest,
    sidecar_mtime_ns: i128 = 0,
    sidecar_bytes: usize = 0,
    parent_agent: ?[]u8 = null,
    tool_use: ?[]u8 = null,

    pub fn clone(self: Discovery, allocator: std.mem.Allocator) !Discovery {
        var copy = self;
        copy.parent_agent = null;
        copy.tool_use = null;
        errdefer copy.deinit(allocator);
        copy.parent_agent = try dupOpt(allocator, self.parent_agent);
        copy.tool_use = try dupOpt(allocator, self.tool_use);
        return copy;
    }

    pub fn deinit(self: *Discovery, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.parent_agent);
        freeOpt(allocator, self.tool_use);
        self.parent_agent = null;
        self.tool_use = null;
    }

    pub fn sidecarMtime(self: Discovery) ?i128 {
        const state = self.sidecar orelse return null;
        return if (state == .absent) null else self.sidecar_mtime_ns;
    }
};

const empty_digest: [71]u8 = ("sha256:" ++
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855").*;

pub const Limitations = struct {
    inline_sidechain_records: usize = 0,
    unlocated_spawn_count: usize = 0,
    worker_parent_unread: bool = false,
    worker_parent_missing: bool = false,
};

pub const PathIdentity = struct {
    stem: []const u8,
    transcript: bool = false,
    agent: ?[]const u8 = null,
    current_layout: bool = false,
    layout_root: ?[]const u8 = null,
    /// The run directory of a worker under `<session>/subagents/workflows/<run>/`.
    workflow_run: ?[]const u8 = null,
    base: []const u8 = ".",

    pub fn layoutNamed(self: PathIdentity) bool {
        return self.transcript and (isUuid(self.stem) or self.agent != null);
    }

    /// Names `agent` under `root` as written beside this transcript. A workflow run keeps
    /// its own directory, and Claude Code continues a resumed workflow worker in a direct
    /// transcript with the same agent ID, so the run is part of the name.
    pub fn workerSessionId(
        self: PathIdentity,
        allocator: std.mem.Allocator,
        root: []const u8,
        agent: []const u8,
    ) ![]u8 {
        if (self.workflow_run) |run| {
            return std.fmt.allocPrint(allocator, "{s}/workflows/{s}/agent-{s}", .{
                root,
                run,
                agent,
            });
        }
        return std.fmt.allocPrint(allocator, "{s}/agent-{s}", .{ root, agent });
    }

    pub fn read(path: []const u8) PathIdentity {
        const name = std.fs.path.basename(path);
        var identity = PathIdentity{ .stem = name, .base = std.fs.path.dirname(path) orelse "." };
        for ([_][]const u8{ ".jsonl.zst", ".jsonl" }) |extension| {
            if (!std.mem.endsWith(u8, name, extension)) continue;
            identity.stem = name[0 .. name.len - extension.len];
            identity.transcript = true;
            break;
        }
        const stem = identity.stem;
        if (!std.mem.startsWith(u8, stem, "agent-") or stem.len == "agent-".len) return identity;
        identity.agent = stem["agent-".len..];
        const directory = std.fs.path.dirname(path) orelse return identity;
        var subagents = directory;
        var workflow_run: ?[]const u8 = null;
        if (!eql(std.fs.path.basename(directory), "subagents")) {
            const workflows = std.fs.path.dirname(directory) orelse return identity;
            if (!eql(std.fs.path.basename(workflows), "workflows")) return identity;
            subagents = std.fs.path.dirname(workflows) orelse return identity;
            if (!eql(std.fs.path.basename(subagents), "subagents")) return identity;
            workflow_run = std.fs.path.basename(directory);
        }
        const session_directory = std.fs.path.dirname(subagents) orelse return identity;
        identity.current_layout = true;
        identity.workflow_run = workflow_run;
        identity.layout_root = std.fs.path.basename(session_directory);
        identity.base = std.fs.path.dirname(session_directory) orelse ".";
        return identity;
    }
};

fn isPathComponent(text: []const u8) bool {
    if (text.len == 0 or eql(text, ".") or eql(text, "..")) return false;
    return std.mem.indexOfAny(u8, text, "/\\") == null;
}

pub fn isUuid(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |byte, index| {
        if (index == 8 or index == 13 or index == 18 or index == 23) {
            if (byte != '-') return false;
        } else if (!std.ascii.isHex(byte)) {
            return false;
        }
    }
    return true;
}

// Claude Code writes one orchestration journal per workflow run beside that
// workflow's worker transcripts. Journal records carry no transcript signature, so
// corpus discovery recognizes them by both their layout and their first record.
const workflow_journal_name = "journal.jsonl";
const workflow_journal_types = [_][]const u8{ "launched", "started", "result" };

/// Matches `<session-uuid>/subagents/workflows/<workflow-id>/journal.jsonl`.
pub fn isWorkflowJournalPath(path: []const u8) bool {
    if (!eql(std.fs.path.basename(path), workflow_journal_name)) return false;
    const workflow = std.fs.path.dirname(path) orelse return false;
    const workflows = std.fs.path.dirname(workflow) orelse return false;
    if (!eql(std.fs.path.basename(workflows), "workflows")) return false;
    const subagents = std.fs.path.dirname(workflows) orelse return false;
    if (!eql(std.fs.path.basename(subagents), "subagents")) return false;
    const session = std.fs.path.dirname(subagents) orelse return false;
    return isUuid(std.fs.path.basename(session));
}

/// A journal record has a journal type and no Claude, Codex or Pi signature.
pub fn isWorkflowJournalRecord(root: std.json.ObjectMap) bool {
    const entry_type = stringField(root, "type") orelse return false;
    return oneOf(entry_type, &workflow_journal_types) and signature(root, 1) == .neutral;
}

test "workflow journal paths require the session workflow layout" {
    const session = "/p/-repo/d0000000-0000-4000-8000-000000000001";
    const matching = [_][]const u8{
        session ++ "/subagents/workflows/wf_1/journal.jsonl",
        "d0000000-0000-4000-8000-000000000001/subagents/workflows/wf_1/journal.jsonl",
    };
    for (matching) |path| try std.testing.expect(isWorkflowJournalPath(path));
    const other = [_][]const u8{
        session ++ "/subagents/workflows/wf_1/agent-a1.jsonl",
        session ++ "/subagents/workflows/wf_1/journal.jsonl.zst",
        session ++ "/subagents/workflows/wf_1/Journal.jsonl",
        session ++ "/subagents/workflows/journal.jsonl",
        session ++ "/subagents/journal.jsonl",
        session ++ "/subagents/other/wf_1/journal.jsonl",
        session ++ "/agents/workflows/wf_1/journal.jsonl",
        session ++ "/subagents/workflows/wf_1/nested/journal.jsonl",
        "/p/-repo/not-a-session/subagents/workflows/wf_1/journal.jsonl",
        "/p/-repo/d0000000-0000-4000-8000-00000000000/subagents/workflows/wf_1/journal.jsonl",
        "subagents/workflows/wf_1/journal.jsonl",
        "journal.jsonl",
    };
    for (other) |path| try std.testing.expect(!isWorkflowJournalPath(path));
}

test "worker layouts name direct and workflow workers apart" {
    const project = "/p/-repo";
    const session = "d0000000-0000-4000-8000-000000000001";
    const Case = struct { path: []const u8, run: ?[]const u8, id: []const u8 };
    const current = [_]Case{
        .{
            .path = project ++ "/" ++ session ++ "/subagents/agent-a1.jsonl",
            .run = null,
            .id = session ++ "/agent-a1",
        },
        .{
            .path = project ++ "/" ++ session ++ "/subagents/workflows/wf_1/agent-a1.jsonl.zst",
            .run = "wf_1",
            .id = session ++ "/workflows/wf_1/agent-a1",
        },
    };
    for (current) |case| {
        const identity = PathIdentity.read(case.path);
        try std.testing.expect(identity.current_layout);
        try std.testing.expectEqualStrings(session, identity.layout_root.?);
        try std.testing.expectEqualStrings(project, identity.base);
        try std.testing.expectEqualDeep(case.run, identity.workflow_run);
        const id = try identity.workerSessionId(std.testing.allocator, session, "a1");
        defer std.testing.allocator.free(id);
        try std.testing.expectEqualStrings(case.id, id);
    }
    const other = [_][]const u8{
        project ++ "/" ++ session ++ "/subagents/workflows/agent-a1.jsonl",
        project ++ "/" ++ session ++ "/subagents/other/wf_1/agent-a1.jsonl",
        project ++ "/" ++ session ++ "/agents/workflows/wf_1/agent-a1.jsonl",
        project ++ "/" ++ session ++ "/subagents/workflows/wf_1/nested/agent-a1.jsonl",
        "workflows/wf_1/agent-a1.jsonl",
        project ++ "/agent-a1.jsonl",
    };
    for (other) |path| {
        const identity = PathIdentity.read(path);
        try std.testing.expect(!identity.current_layout);
        try std.testing.expectEqual(@as(?[]const u8, null), identity.workflow_run);
    }
}

test "workflow journal records have a journal type and no source signature" {
    const journal = [_][]const u8{
        \\{"type":"launched"}
        ,
        \\{"type":"started","agentId":"a1","key":"k","label":"l","phase":"p"}
        ,
        \\{"type":"result","agentId":"a1","key":"k","sessionId":"s","result":{},"toolsUsed":[]}
        ,
    };
    const other = [_][]const u8{
        \\{"type":"user","uuid":"u","sessionId":"s","message":{"role":"user","content":"x"}}
        ,
        \\{"type":"launched","record_type":"state"}
        ,
        \\{"type":"response_item","payload":{"type":"message"}}
        ,
        \\{"type":"paused"}
        ,
        \\{"type":7}
        ,
        \\{"kind":"launched"}
        ,
    };
    for (journal ++ other, 0..) |line, index| {
        const testing_allocator = std.testing.allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, testing_allocator, line, .{});
        defer parsed.deinit();
        const root = valueObject(parsed.value).?;
        try std.testing.expectEqual(index < journal.len, isWorkflowJournalRecord(root));
    }
}

const Prefix = struct {
    done: bool = false,
    first_session_id: ?[]const u8 = null,
    seed: ?usize = null,
    earliest: ?[]const u8 = null,
    earliest_ms: ?i64 = null,

    fn observe(self: *Prefix, record: Record, index: usize) void {
        if (self.done) return;
        if (!seedsPrefix(record.line, record.end_offset)) {
            self.done = true;
            return;
        }
        if (self.first_session_id == null) self.first_session_id = record.session_id;
        if (record.timestamp) |timestamp| self.noteTimestamp(timestamp);
        const seed = record.kind.isConversation() and record.session_id != null and
            record.cwd != null and record.timestamp != null;
        if (seed) {
            self.seed = index;
            self.done = true;
        }
    }

    fn noteTimestamp(self: *Prefix, timestamp: []const u8) void {
        const millis = core.iso_time.parseIsoTimestampMillis(timestamp);
        if (self.earliest == null) {
            self.earliest = timestamp;
            self.earliest_ms = millis;
            return;
        }
        const candidate = millis orelse return;
        if (self.earliest_ms == null or candidate < self.earliest_ms.?) {
            self.earliest = timestamp;
            self.earliest_ms = candidate;
        }
    }
};

pub const ClaudeParser = struct {
    allocator: std.mem.Allocator,
    trace: *CanonicalSessionTrace,
    options: TraceParseOptions,
    summary: bool,
    arena_state: std.heap.ArenaAllocator,
    records: std.ArrayList(Record) = .empty,
    prefix: Prefix = .{},
    declared: ?Declarations = null,
    tool_indices: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        trace: *CanonicalSessionTrace,
        options: TraceParseOptions,
        summary: bool,
    ) ClaudeParser {
        return .{
            .allocator = allocator,
            .trace = trace,
            .options = options,
            .summary = summary,
            .arena_state = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *ClaudeParser) void {
        self.arena_state.deinit();
    }

    fn arena(self: *ClaudeParser) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    pub fn apply(
        self: *ClaudeParser,
        root: std.json.ObjectMap,
        line_number: usize,
        end_offset: usize,
        line: []const u8,
    ) !void {
        const extractor = Extractor{
            .arena = self.arena(),
            .summary = self.summary,
            .include_tool_output_parts = self.options.include_tool_output_parts,
            .include_message_bodies = self.options.include_message_bodies,
        };
        var record = try extractor.record(root, line_number, end_offset);
        if (record.uuid != null) record.content_digest = fastContentDigest(line);
        if (!self.summary and self.options.include_occurrences) {
            record.occurrence = try self.appendOccurrence(root, record, line);
        }
        self.prefix.observe(record, self.records.items.len);
        try self.records.append(self.arena(), record);
    }

    fn appendOccurrence(
        self: *ClaudeParser,
        root: std.json.ObjectMap,
        record: Record,
        line: []const u8,
    ) !usize {
        const entry_type = stringField(root, "type") orelse "unknown";
        const message = objectField(root, "message");
        const role = if (message) |value| stringField(value, "role") else null;
        const modeled = record.kind.modeledPayload();
        var occurrence = try TraceOccurrence.init(
            self.allocator,
            self.trace.session.path,
            line_number_of(record),
            self.trace.occurrences.items.len,
            null,
            entry_type,
            record.subtype orelse role,
            role,
            if (modeled) record.text orelse record.title else null,
            !modeled,
        );
        errdefer occurrence.deinit(self.allocator);
        occurrence.format = .claude_code_jsonl;
        occurrence.message_visible = false;
        occurrence.timestamp = try dupOpt(self.allocator, record.timestamp);
        occurrence.native_id = try dupOpt(self.allocator, stringField(root, "uuid"));
        occurrence.native_parent_id = try dupOpt(self.allocator, stringField(root, "parentUuid"));
        if (self.options.include_occurrence_payloads and modeled) {
            occurrence.payload_json = try payloadJsonAlloc(self.allocator, root);
        }
        if (self.options.include_raw) occurrence.raw_json = try self.allocator.dupe(u8, line);
        try self.trace.occurrences.append(self.allocator, occurrence);
        return self.trace.occurrences.items.len - 1;
    }

    fn line_number_of(record: Record) usize {
        return record.line;
    }

    pub fn finish(self: *ClaudeParser, io: std.Io, source_mtime_ns: i128) !void {
        const records = self.records.items;
        var session = &self.trace.session;
        session.source_format = .claude_code_jsonl;
        try replaceOpt(self.allocator, &session.originator, "claude-code");
        const identity = try self.resolveIdentity(io);
        const graph = try turns_mod.build(self.arena(), records, identity.worker);
        self.trace.claude_limitations.inline_sidechain_records = graph.inline_sidechain_records;
        for (graph.missing_uuid_lines) |line| {
            try self.warn(line, "Claude conversation record without uuid");
        }
        for (graph.duplicate_uuid_lines) |line| try self.warn(line, "duplicate Claude record uuid");
        const accounting = try tokens_mod.account(
            self.arena(),
            records,
            graph.modeled,
            identity.conflict,
        );
        for (accounting.rows) |row| {
            if (row.kind == .invalid_id) {
                try self.warn(records[row.record].line, "Claude response without a message id");
            }
        }
        const as_of_ns = self.options.as_of_ns orelse std.Io.Clock.real.now(io).nanoseconds;
        const age_secs = @divTrunc(as_of_ns - source_mtime_ns, std.time.ns_per_s);
        const freshness = turns_mod.Freshness{
            .fresh = age_secs <= self.options.ongoing_threshold_secs,
            .request_in_flight = accounting.request_in_flight,
        };
        if (self.summary) {
            try self.finishSummary(&graph, accounting, freshness);
            return;
        }
        const index = try turns_mod.indexTurns(self.arena(), &graph);
        const outcomes = try self.arena().alloc(turns_mod.Outcome, graph.turns.len);
        for (outcomes, 0..) |*outcome, turn| {
            outcome.* = try turns_mod.evaluate(
                self.arena(),
                records,
                &graph,
                &index,
                @intCast(turn),
                freshness,
                self.options.include_message_bodies,
            );
        }
        const last_turn = if (graph.turns.len > 0) graph.turns.len - 1 else null;
        const active = graph.active_turn orelse last_turn;
        const active_outcome = if (active) |turn| outcomes[turn] else null;
        try self.applySessionFields(&graph, active_outcome, accounting);
        try self.emitTurns(&graph, outcomes, accounting);
        try self.emitTools(&graph, accounting, identity);
        try self.updateOccurrences(&graph);
        if (self.options.include_token_events) try self.emitTokenEvents(&graph, accounting);
    }

    fn finishSummary(
        self: *ClaudeParser,
        graph: *const turns_mod.Graph,
        accounting: tokens_mod.Accounting,
        freshness: turns_mod.Freshness,
    ) !void {
        const last_turn: ?u32 = if (graph.turns.len > 0)
            @intCast(graph.turns.len - 1)
        else
            null;
        const active = graph.active_turn orelse last_turn;
        const active_outcome = if (active) |turn|
            try turns_mod.evaluateSingleSummaryTurn(
                self.arena(),
                self.records.items,
                graph,
                turn,
                freshness,
            )
        else
            null;
        try self.applySessionFields(graph, active_outcome, accounting);
        try self.countSpawnEdges(graph, accounting);
    }

    const Identity = struct {
        worker: bool = false,
        conflict: bool = false,
        agent: ?[]const u8 = null,
        root: ?[]const u8 = null,
        sidecar_call: ?[]const u8 = null,
    };

    fn resolveIdentity(self: *ClaudeParser, io: std.Io) !Identity {
        const path_identity = PathIdentity.read(self.trace.session.path);
        const session = &self.trace.session;
        var identity = Identity{
            .worker = path_identity.agent != null,
            .agent = path_identity.agent,
        };
        try self.applyPrefixFields();
        const agent = path_identity.agent orelse {
            const stem = path_identity.stem;
            const id = if (isUuid(stem)) stem else self.prefix.first_session_id;
            try replaceNullable(self.allocator, &session.session_id, id);
            try replaceNullable(self.allocator, &session.root_session_id, id);
            identity.root = id;
            return identity;
        };
        identity.root = if (path_identity.current_layout)
            path_identity.layout_root
        else
            self.prefix.first_session_id;
        session.is_external_worker = true;
        if (identity.root) |root| {
            const id = try path_identity.workerSessionId(self.allocator, root, agent);
            freeOpt(self.allocator, session.session_id);
            session.session_id = id;
            try replaceOpt(self.allocator, &session.root_session_id, root);
        }
        try self.checkWorkerRecords(&identity);
        try self.applyDiscovery(io, &identity, path_identity);
        return identity;
    }

    fn applyPrefixFields(self: *ClaudeParser) !void {
        const session = &self.trace.session;
        try replaceNullable(self.allocator, &session.start_time, self.prefix.earliest);
        const seed = self.records.items[self.prefix.seed orelse return];
        try replaceNullable(self.allocator, &session.cwd, seed.cwd);
        try replaceNullable(self.allocator, &session.git_branch, seed.git_branch);
        try replaceNullable(self.allocator, &session.cli_version, seed.version);
    }

    fn checkWorkerRecords(self: *ClaudeParser, identity: *Identity) !void {
        for (self.records.items) |record| {
            const root_mismatch = if (record.session_id) |value|
                identity.root == null or !std.mem.eql(u8, value, identity.root.?)
            else
                false;
            const agent_mismatch = if (record.agent_id) |value|
                !std.mem.eql(u8, value, identity.agent.?)
            else
                false;
            if (!root_mismatch and !agent_mismatch) continue;
            identity.conflict = true;
            self.trace.session.lineage_conflict = true;
            try self.warn(record.line, "Claude worker record contradicts its discovery identity");
        }
    }

    fn applyDiscovery(
        self: *ClaudeParser,
        io: std.Io,
        identity: *Identity,
        layout: PathIdentity,
    ) !void {
        const session = &self.trace.session;
        const discovery = if (self.options.claude_discovery) |given|
            try given.clone(self.allocator)
        else
            try self.readDiscovery(io, layout);
        self.trace.claude_discovery = discovery;
        if (self.options.claude_discovery == null) {
            self.trace.claude_discovery_bytes = discovery.sidecar_bytes;
        }
        const facts = self.trace.claude_discovery.?;
        const root = identity.root;
        if (layout.current_layout) {
            if (facts.sidecar != .parsed) {
                session.lineage_conflict = true;
                self.trace.claude_limitations.worker_parent_unread = true;
                return;
            }
            identity.sidecar_call = facts.tool_use;
            if (root) |value| {
                if (facts.parent_agent) |parent| {
                    // `parentAdmitted` finds the parent beside this transcript.
                    const id = try layout.workerSessionId(self.allocator, value, parent);
                    freeOpt(self.allocator, session.control_parent_session_id);
                    session.control_parent_session_id = id;
                } else {
                    try replaceOpt(self.allocator, &session.control_parent_session_id, value);
                }
            }
        } else {
            try replaceNullable(self.allocator, &session.control_parent_session_id, root);
        }
        const parent_root = root orelse return;
        if (!try self.parentAdmitted(parent_root, facts, layout)) {
            session.lineage_conflict = true;
            self.trace.claude_limitations.worker_parent_missing = true;
        }
    }

    fn parentAdmitted(
        self: *ClaudeParser,
        root: []const u8,
        facts: Discovery,
        layout: PathIdentity,
    ) !bool {
        const admission = self.options.admission orelse return false;
        if (!isUuid(root)) return false;
        var directory = layout.base;
        var stem = root;
        if (facts.parent_agent) |parent| {
            if (!isPathComponent(parent)) return false;
            stem = try std.fmt.allocPrint(self.arena(), "agent-{s}", .{parent});
            directory = std.fs.path.dirname(self.trace.session.path) orelse ".";
        }
        for ([_][]const u8{ ".jsonl", ".jsonl.zst" }) |extension| {
            const name = try std.mem.concat(self.arena(), u8, &.{ stem, extension });
            const path = try std.fs.path.join(self.arena(), &.{ directory, name });
            if (admission.admits(path)) return true;
        }
        return false;
    }

    fn readDiscovery(self: *ClaudeParser, io: std.Io, layout: PathIdentity) !Discovery {
        var discovery = Discovery{};
        errdefer discovery.deinit(self.allocator);
        if (layout.current_layout) try self.readSidecar(io, layout.agent.?, &discovery);
        return discovery;
    }

    fn readSidecar(
        self: *ClaudeParser,
        io: std.Io,
        agent: []const u8,
        discovery: *Discovery,
    ) !void {
        const directory = std.fs.path.dirname(self.trace.session.path) orelse ".";
        const name = try std.fmt.allocPrint(self.arena(), "agent-{s}.meta.json", .{agent});
        const sidecar_path = try std.fs.path.join(self.arena(), &.{ directory, name });
        const directory_handle = self.options.sidecar_dir orelse std.Io.Dir.cwd();
        const opened = if (std.fs.path.isAbsolute(sidecar_path))
            std.Io.Dir.openFileAbsolute(io, sidecar_path, .{})
        else
            directory_handle.openFile(io, sidecar_path, .{});
        discovery.sidecar = .absent;
        const file = opened catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => {
                discovery.sidecar = .unreadable;
                return;
            },
        };
        defer file.close(io);
        discovery.sidecar = .unreadable;
        const stat = file.stat(io) catch return;
        discovery.sidecar_mtime_ns = stat.mtime.nanoseconds;
        if (stat.size > sidecar_bytes_max) return;
        var reader = file.reader(io, &.{});
        const limit: std.Io.Limit = .limited(sidecar_bytes_max);
        const remaining = reader.interface.allocRemaining(self.arena(), limit);
        const bytes = remaining catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        discovery.sidecar_digest = digestOf(bytes);
        discovery.sidecar_bytes = bytes.len;
        const fields = try parseSidecar(self.arena(), bytes) orelse return;
        discovery.parent_agent = try dupOpt(self.allocator, fields.parent_agent);
        discovery.tool_use = try dupOpt(self.allocator, fields.tool_use);
        discovery.sidecar = .parsed;
    }

    const SidecarFields = struct {
        parent_agent: ?[]const u8 = null,
        tool_use: ?[]const u8 = null,
    };

    fn parseSidecar(arena_allocator: std.mem.Allocator, bytes: []const u8) !?SidecarFields {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_allocator, bytes, .{});
        const value = parsed catch |err|
            switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
        const object = valueObject(value) orelse return null;
        var fields = SidecarFields{};
        if (object.get("parentAgentId")) |raw| {
            fields.parent_agent = switch (raw) {
                .string => |text| text,
                else => return null,
            };
        }
        if (object.get("toolUseId")) |raw| {
            fields.tool_use = switch (raw) {
                .string => |text| text,
                else => return null,
            };
        }
        return fields;
    }

    fn applySessionFields(
        self: *ClaudeParser,
        graph: *const turns_mod.Graph,
        active_outcome: ?turns_mod.Outcome,
        accounting: tokens_mod.Accounting,
    ) !void {
        const session = &self.trace.session;
        var latest_ms: ?i64 = null;
        var custom_title: ?[]const u8 = null;
        var ai_title: ?[]const u8 = null;
        for (self.records.items) |record| {
            if (record.timestamp) |timestamp| {
                const millis = core.iso_time.parseIsoTimestampMillis(timestamp);
                const later = millis != null and (latest_ms == null or millis.? >= latest_ms.?);
                if (session.end_time == null or later) {
                    try replaceOpt(self.allocator, &session.end_time, timestamp);
                    if (millis) |value| latest_ms = value;
                }
            }
            if (record.kind == .custom_title and record.title != null) custom_title = record.title;
            if (record.kind == .ai_title and record.title != null) ai_title = record.title;
            if (record.isModelResponse()) {
                if (record.model) |model| try replaceOpt(self.allocator, &session.model, model);
                try replaceNullable(self.allocator, &session.service_tier, record.service_tier);
            }
        }
        try replaceNullable(self.allocator, &session.thread_name, custom_title orelse ai_title);
        session.turn_count = @intCast(graph.turns.len);
        var summer = tokens_mod.Summer{};
        var observations: i64 = 0;
        for (accounting.rows) |row| {
            summer.add(row);
            if (row.kind == .answered and row.has_last_usage) observations += 1;
        }
        applyTotals(session, summer.totals());
        session.token_usage_observation_count = observations;
        const reason = if (active_outcome) |outcome| outcome.reason else "no_turns";
        try replaceOpt(self.allocator, &session.status_reason, reason);
        session.is_ongoing = if (graph.active_turn != null and active_outcome != null)
            active_outcome.?.status == .ongoing
        else
            false;
        session.has_non_linear_branches = graph.hasNonLinearBranches();
        for (graph.turns) |plan| {
            if (plan.fallback) continue;
            const text = self.records.items[plan.anchor].humanPrompt() orelse continue;
            try core.recordPromptExcerpt(self.allocator, session, text);
        }
    }

    fn applyTotals(target: anytype, totals: tokens_mod.Totals) void {
        target.input_tokens = totals.input;
        target.cached_input_tokens = totals.cached;
        target.output_tokens = totals.output;
        target.reasoning_output_tokens = totals.reasoning;
        target.total_tokens = totals.total;
    }

    fn emitTurns(
        self: *ClaudeParser,
        graph: *const turns_mod.Graph,
        outcomes: []const turns_mod.Outcome,
        accounting: tokens_mod.Accounting,
    ) !void {
        const records = self.records.items;
        const summers = try self.arena().alloc(tokens_mod.Summer, graph.turns.len);
        for (summers) |*summer| summer.* = .{};
        for (accounting.rows) |row| {
            if (row.kind == .unanswered) continue;
            const turn = graph.owner[row.record] orelse continue;
            summers[turn].add(row);
        }
        try self.trace.turns.ensureUnusedCapacity(self.allocator, graph.turns.len);
        for (graph.turns, 0..) |plan, turn| {
            const anchor = records[plan.anchor];
            const outcome = outcomes[turn];
            var record = core.TurnRecord{
                .path = try self.allocator.dupe(u8, self.trace.session.path),
                .turn_id = &.{},
                .turn_index = @intCast(turn + 1),
                .status = outcome.status,
                .is_active_branch = graph.on_active[plan.anchor],
            };
            errdefer record.deinit(self.allocator);
            record.turn_id = if (anchor.uuid) |uuid|
                try self.allocator.dupe(u8, uuid)
            else
                try std.fmt.allocPrint(self.allocator, "claude-line-{d}", .{anchor.line});
            try self.fillTurn(&record, plan, anchor, outcome);
            applyTotals(&record, summers[turn].totals());
            self.trace.turns.appendAssumeCapacity(record);
        }
    }

    fn fillTurn(
        self: *ClaudeParser,
        record: *core.TurnRecord,
        plan: turns_mod.TurnPlan,
        anchor: Record,
        outcome: turns_mod.Outcome,
    ) !void {
        const allocator = self.allocator;
        record.session_id = try dupOpt(allocator, self.trace.session.session_id);
        record.started_at = try dupOpt(allocator, anchor.timestamp);
        record.cwd = try dupOpt(allocator, anchor.cwd);
        record.thread_name = try dupOpt(allocator, self.trace.session.thread_name);
        if (!plan.fallback) {
            record.origin = try dupOpt(allocator, anchor.origin);
            if (self.options.include_message_bodies) {
                if (anchor.visibleMessage()) |text| {
                    record.user_message = try allocator.dupe(u8, text);
                    record.user_preview = try core.previewAlloc(allocator, text);
                }
            }
        }
        record.status_reason = try allocator.dupe(u8, outcome.reason);
        record.completed_at = try dupOpt(allocator, outcome.completed_at);
        record.duration_ms = outcome.duration_ms;
        record.@"error" = try dupOpt(allocator, outcome.error_text);
        record.aborted_reason = try dupOpt(allocator, outcome.aborted_reason);
        record.model = try dupOpt(allocator, outcome.model);
        record.reasoning_effort = try dupOpt(allocator, outcome.effort);
        record.has_compaction = outcome.has_compaction;
        if (self.options.include_message_bodies) {
            if (outcome.final_answer) |answer| {
                record.final_answer = try allocator.dupe(u8, answer);
                record.assistant_preview = try core.previewAlloc(allocator, answer);
            }
        }
    }

    const Spawn = struct {
        declaration: u32,
        block: Block,
        result: ?ResultBlock = null,
    };

    const Declarations = std.StringHashMapUnmanaged(Declaration);

    const Declaration = struct {
        record: usize,
        block: usize,

        fn is(self: Declaration, record: usize, block: usize) bool {
            return self.record == record and self.block == block;
        }
    };

    fn declarations(self: *ClaudeParser, graph: *const turns_mod.Graph) !*const Declarations {
        if (self.declared) |*known| return known;
        var first: Declarations = .empty;
        for (self.records.items, 0..) |record, index| {
            if (!graph.modeled[index] or !record.isModelResponse()) continue;
            for (record.blocks, 0..) |block, block_index| {
                if (block.kind != .tool_use) continue;
                const call_id = block.call_id orelse continue;
                const entry = try first.getOrPut(self.arena(), call_id);
                if (!entry.found_existing) entry.value_ptr.* = .{
                    .record = index,
                    .block = block_index,
                };
            }
        }
        self.declared = first;
        return &self.declared.?;
    }

    fn collectSpawns(self: *ClaudeParser, graph: *const turns_mod.Graph) ![]Spawn {
        const first = try self.declarations(graph);
        var spawns: std.ArrayList(Spawn) = .empty;
        var by_call: std.StringHashMapUnmanaged(usize) = .empty;
        for (self.records.items, 0..) |record, index| {
            if (!graph.modeled[index] or !record.isModelResponse()) continue;
            for (record.blocks, 0..) |block, block_index| {
                if (block.kind != .tool_use) continue;
                const call_id = block.call_id orelse continue;
                if (!first.get(call_id).?.is(index, block_index)) continue;
                if (!oneOf(block.name orelse "", &.{ "Agent", "Task" })) continue;
                try by_call.put(self.arena(), call_id, spawns.items.len);
                const spawn = Spawn{ .declaration = @intCast(index), .block = block };
                try spawns.append(self.arena(), spawn);
            }
        }
        for (self.records.items, 0..) |record, index| {
            if (!graph.modeled[index]) continue;
            for (record.results) |result| {
                const position = by_call.get(result.call_id) orelse continue;
                if (spawns.items[position].result == null) spawns.items[position].result = result;
            }
        }
        return spawns.items;
    }

    fn spawnedChild(spawn: Spawn) ?[]const u8 {
        const result = spawn.result orelse return null;
        if (result.is_error) return null;
        return result.spawned_agent;
    }

    const AdmittedSpawn = struct {
        spawn: Spawn,
        result: ResultBlock,
        worker: []const u8,
    };

    fn admittedSpawns(
        self: *ClaudeParser,
        graph: *const turns_mod.Graph,
        accounting: tokens_mod.Accounting,
    ) ![]AdmittedSpawn {
        var admitted: std.ArrayList(AdmittedSpawn) = .empty;
        const root = self.trace.session.root_session_id;
        // A spawned worker is written beside its spawner, as `parentAdmitted` assumes.
        const layout = PathIdentity.read(self.trace.session.path);
        for (try self.collectSpawns(graph)) |spawn| {
            if (!accounting.here_records[spawn.declaration]) {
                self.trace.claude_limitations.unlocated_spawn_count += 1;
                continue;
            }
            const agent = spawnedChild(spawn) orelse continue;
            if (root == null) {
                self.trace.claude_limitations.unlocated_spawn_count += 1;
                continue;
            }
            const worker = try layout.workerSessionId(self.arena(), root.?, agent);
            try admitted.append(self.arena(), .{
                .spawn = spawn,
                .result = spawn.result.?,
                .worker = worker,
            });
        }
        self.trace.session.spawned_worker_count = @intCast(admitted.items.len);
        return admitted.items;
    }

    fn countSpawnEdges(
        self: *ClaudeParser,
        graph: *const turns_mod.Graph,
        accounting: tokens_mod.Accounting,
    ) !void {
        _ = try self.admittedSpawns(graph, accounting);
    }

    fn emitEdges(
        self: *ClaudeParser,
        graph: *const turns_mod.Graph,
        accounting: tokens_mod.Accounting,
        identity: Identity,
    ) !void {
        const session = &self.trace.session;
        if (identity.sidecar_call) |call_id| {
            try self.appendEdge(.{
                .parent_session_id = session.control_parent_session_id,
                .worker_session_id = session.session_id,
                .worker_path = session.path,
                .call_id = call_id,
            });
        }
        for (try self.admittedSpawns(graph, accounting)) |admitted| {
            const spawn = admitted.spawn;
            try self.appendEdge(.{
                .parent_session_id = session.session_id,
                .worker_session_id = admitted.worker,
                .parent_path = session.path,
                .call_id = spawn.block.call_id,
                .agent_role = spawn.block.agent_role,
                .agent_nickname = spawn.block.agent_nickname,
                .model = admitted.result.resolved_model orelse spawn.block.model,
                .spawned_at = self.records.items[spawn.declaration].timestamp,
                .worker_status = admitted.result.worker_status,
            });
            if (graph.owner[spawn.declaration]) |turn| {
                self.trace.turns.items[turn].spawned_worker_count += 1;
            }
        }
    }

    const EdgeFields = struct {
        parent_session_id: ?[]const u8 = null,
        worker_session_id: ?[]const u8 = null,
        parent_path: ?[]const u8 = null,
        worker_path: ?[]const u8 = null,
        call_id: ?[]const u8 = null,
        agent_role: ?[]const u8 = null,
        agent_nickname: ?[]const u8 = null,
        model: ?[]const u8 = null,
        spawned_at: ?[]const u8 = null,
        worker_status: ?[]const u8 = null,
    };

    fn appendEdge(self: *ClaudeParser, fields: EdgeFields) !void {
        var edge = core.SessionGraphEdge{};
        errdefer edge.deinit(self.allocator);
        inline for (@typeInfo(EdgeFields).@"struct".field_names) |name| {
            @field(edge, name) = try dupOpt(self.allocator, @field(fields, name));
        }
        try self.trace.graph_edges.append(self.allocator, edge);
    }

    const EarlyResult = struct {
        record: usize,
        result: ResultBlock,
    };

    fn emitTools(
        self: *ClaudeParser,
        graph: *const turns_mod.Graph,
        accounting: tokens_mod.Accounting,
        identity: Identity,
    ) !void {
        const first = try self.declarations(graph);
        var finalized: std.StringHashMapUnmanaged(void) = .empty;
        var early: std.StringHashMapUnmanaged(EarlyResult) = .empty;
        for (self.records.items, 0..) |record, index| {
            if (!graph.modeled[index]) continue;
            const turn = graph.owner[index];
            if (record.isModelResponse()) {
                for (record.blocks, 0..) |block, block_index| {
                    if (block.kind != .tool_use) continue;
                    const call_id = block.call_id orelse continue;
                    if (!first.get(call_id).?.is(index, block_index)) continue;
                    try self.declareTool(record, block, call_id, turn);
                    const waiting = early.get(call_id) orelse continue;
                    try self.finalizeTool(self.records.items[waiting.record], waiting.result, turn);
                }
            }
            for (record.results) |result| {
                const entry = try finalized.getOrPut(self.arena(), result.call_id);
                if (entry.found_existing) continue;
                const declaration = first.get(result.call_id);
                if (declaration != null and declaration.?.record > index) {
                    const waiting = EarlyResult{ .record = index, .result = result };
                    try early.put(self.arena(), result.call_id, waiting);
                    continue;
                }
                try self.finalizeTool(record, result, turn);
            }
        }
        for (self.trace.tools.items) |*tool| {
            if (tool.lifecycle_status == .declared) tool.lifecycle_status = .unresolved;
            try core.finishToolOutputParts(self.allocator, tool);
        }
        try self.emitEdges(graph, accounting, identity);
    }

    fn newTool(self: *ClaudeParser, call_id: []const u8, turn: ?u32) !core.ToolLifecycleRecord {
        const path = try self.allocator.dupe(u8, self.trace.session.path);
        var tool = core.ToolLifecycleRecord{ .path = path };
        errdefer tool.deinit(self.allocator);
        tool.session_id = try dupOpt(self.allocator, self.trace.session.session_id);
        tool.call_id = try self.allocator.dupe(u8, call_id);
        if (turn) |position| {
            const owner = self.trace.turns.items[position];
            tool.turn_index = owner.turn_index;
            tool.turn_id = try self.allocator.dupe(u8, owner.turn_id);
        }
        return tool;
    }

    fn declareTool(
        self: *ClaudeParser,
        record: Record,
        block: Block,
        call_id: []const u8,
        turn: ?u32,
    ) !void {
        var tool = try self.newTool(call_id, turn);
        var owned = true;
        errdefer if (owned) tool.deinit(self.allocator);
        const name = block.name orelse "unknown";
        tool.tool_name = try self.allocator.dupe(u8, name);
        tool.kind = toolKind(name);
        tool.namespace = try core.namespaceFromName(self.allocator, name);
        tool.arguments_json = try dupOpt(self.allocator, block.input_json);
        if (std.mem.eql(u8, name, "Bash")) {
            tool.command_text = try dupOpt(self.allocator, block.command);
        }
        try applyClaudeFileOp(self.allocator, &tool, name, block.input_json);
        tool.started_at = try dupOpt(self.allocator, record.timestamp);
        tool.cwd = try dupOpt(self.allocator, record.cwd);
        tool.lifecycle_status = .declared;
        tool.declared_line = @intCast(record.line);
        try self.trace.tools.append(self.allocator, tool);
        owned = false;
        const inserted = self.trace.tools.items.len - 1;
        if (self.options.max_tools == null) {
            const key = self.trace.tools.items[inserted].call_id.?;
            try self.tool_indices.put(self.arena(), key, inserted);
        }
        if (turn) |position| self.trace.turns.items[position].tool_count += 1;
        try core.retainNewestTools(self.allocator, self.trace, self.options.max_tools);
    }

    fn findTool(self: *ClaudeParser, call_id: []const u8) ?usize {
        if (self.options.max_tools == null) return self.tool_indices.get(call_id);
        var position = self.trace.tools.items.len;
        while (position > 0) {
            position -= 1;
            const existing = self.trace.tools.items[position].call_id orelse continue;
            if (std.mem.eql(u8, existing, call_id)) return position;
        }
        return null;
    }

    fn finalizeTool(self: *ClaudeParser, record: Record, result: ResultBlock, turn: ?u32) !void {
        if (self.trace.omitted_tool_call_ids.contains(result.call_id)) return;
        const position = self.findTool(result.call_id) orelse blk: {
            var tool = try self.newTool(result.call_id, turn);
            var owned = true;
            errdefer if (owned) tool.deinit(self.allocator);
            tool.lifecycle_status = .inferred;
            try self.trace.tools.append(self.allocator, tool);
            owned = false;
            const inserted = self.trace.tools.items.len - 1;
            if (self.options.max_tools == null) {
                try self.tool_indices.put(
                    self.arena(),
                    self.trace.tools.items[inserted].call_id.?,
                    inserted,
                );
            }
            try core.retainNewestTools(self.allocator, self.trace, self.options.max_tools);
            break :blk self.findTool(result.call_id) orelse return;
        };
        const tool = &self.trace.tools.items[position];
        try replaceOpt(self.allocator, &tool.output_text, result.text);
        try replaceNullable(self.allocator, &tool.completed_at, record.timestamp);
        tool.finalized_line = @intCast(record.line);
        if (result.is_error and eql(tool.tool_name, "Bash")) {
            tool.exit_code = reportedExitCode(result.first_text);
        }
        tool.lifecycle_status = if (result.is_error) .failed else .completed;
        tool.failed_part_seen = result.is_error and result.has_parts;
        if (!self.options.include_tool_output_parts) return;
        const source_event_id = if (record.occurrence) |occurrence|
            self.trace.occurrences.items[occurrence].sourceEventId()
        else
            null;
        for (result.parts) |part| {
            const json = try std.json.Stringify.valueAlloc(self.allocator, .{
                .source_event_id = source_event_id,
                .line_number = record.line,
                .timestamp = record.timestamp,
                .payload_pointer = part.pointer,
                .text = part.text,
                .process_results = no_process_results,
                .is_error = result.is_error,
            }, .{});
            errdefer self.allocator.free(json);
            try tool.output_parts.append(self.allocator, json);
        }
    }

    fn updateOccurrences(self: *ClaudeParser, graph: *const turns_mod.Graph) !void {
        for (self.records.items, 0..) |record, index| {
            const position = record.occurrence orelse continue;
            const occurrence = &self.trace.occurrences.items[position];
            const turn = if (graph.modeled[index]) graph.owner[index] else null;
            occurrence.turn_index = if (turn) |value| @intCast(value + 1) else null;
            if (!graph.modeled[index]) continue;
            const visible_response = record.isModelResponse() and record.hasText();
            const opening = if (turn) |value|
                graph.turns[value].anchor == index and !graph.turns[value].fallback
            else
                false;
            const visible_input = opening and record.visibleOrigin() and record.text != null;
            occurrence.message_visible = visible_response or visible_input;
            if (occurrence.message_visible) {
                occurrence.message_id = try dupOpt(self.allocator, record.uuid);
            }
        }
    }

    fn emitTokenEvents(
        self: *ClaudeParser,
        graph: *const turns_mod.Graph,
        accounting: tokens_mod.Accounting,
    ) !void {
        for (accounting.rows) |row| {
            const record = self.records.items[row.record];
            const occurrence = record.occurrence orelse return error.TokenEventOccurrenceMissing;
            var event = core.TokenEventRecord{ .occurrence_index = occurrence, .turn_index = null };
            errdefer event.deinit(self.allocator);
            if (row.kind != .unanswered) {
                if (graph.owner[row.record]) |turn| event.turn_index = @intCast(turn + 1);
                event.model = try dupOpt(self.allocator, record.model);
                event.service_tier = try dupOpt(self.allocator, record.service_tier);
            }
            event.has_last_usage = row.has_last_usage;
            event.usage_model = "per-request";
            event.request_key = try dupOpt(self.allocator, row.key);
            event.request_record = if (row.authorship) |value| @tagName(value) else null;
            event.usage_finality = if (row.finality) |value| @tagName(value) else null;
            event.quantity_state = if (row.kind == .unanswered)
                null
            else
                @tagName(row.quantity.state);
            if (row.quantity.usable()) fillCounters(&event, row.quantity);
            try self.trace.token_events.append(self.allocator, event);
        }
    }

    fn fillCounters(event: *core.TokenEventRecord, quantity: Quantity) void {
        event.input_tokens = quantity.input;
        event.cached_input_tokens = quantity.cached;
        event.output_tokens = quantity.output;
        event.reasoning_output_tokens = quantity.reasoning;
        event.total_tokens = quantity.total;
        event.last_input_tokens = quantity.input;
        event.last_cached_input_tokens = quantity.cached;
        event.last_output_tokens = quantity.output;
        event.last_reasoning_output_tokens = quantity.reasoning;
        event.last_total_tokens = quantity.total;
        event.cache_creation_input_tokens = quantity.cache_creation;
    }

    fn warn(self: *ClaudeParser, line: usize, description: []const u8) !void {
        const warning = try std.fmt.allocPrint(
            self.allocator,
            "{s}:{d}: {s}",
            .{ self.trace.session.path, line, description },
        );
        errdefer self.allocator.free(warning);
        try self.trace.warnings.append(self.allocator, warning);
    }
};

pub fn toolKind(name: []const u8) core.ToolKind {
    if (std.mem.eql(u8, name, "Bash")) return .exec_command;
    if (oneOf(name, &.{ "Edit", "MultiEdit", "Write", "NotebookEdit" })) return .patch_apply;
    if (oneOf(name, &.{ "Agent", "Task" })) return .spawn_agent;
    if (std.mem.eql(u8, name, "WebSearch")) return .web_search;
    if (std.mem.startsWith(u8, name, "mcp__")) return .mcp_tool;
    return .unknown;
}

fn applyClaudeFileOp(
    allocator: std.mem.Allocator,
    tool: *core.ToolLifecycleRecord,
    name: []const u8,
    input_json: ?[]const u8,
) !void {
    const op: core.FileOp = if (std.mem.eql(u8, name, "Read"))
        .read
    else if (oneOf(name, &.{ "Edit", "MultiEdit", "NotebookEdit" }))
        .edit
    else if (std.mem.eql(u8, name, "Write"))
        .write
    else
        return;
    tool.file_op = op;
    const raw = input_json orelse return;
    const decoded = std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    const parsed = decoded catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer parsed.deinit();
    const obj = valueObject(parsed.value) orelse return;
    const path = stringField(obj, "file_path") orelse
        stringField(obj, "notebook_path") orelse
        stringField(obj, "path") orelse return;
    try core.appendUniquePath(allocator, &tool.touched_paths, path);
}

pub fn reportedExitCode(first_text: ?[]const u8) ?i64 {
    const text = first_text orelse return null;
    const prefix = "Exit code ";
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    const rest = text[prefix.len..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    const digits = std.mem.trimEnd(u8, rest[0..end], "\r");
    return std.fmt.parseInt(i64, digits, 10) catch null;
}

fn digestOf(bytes: []const u8) [71]u8 {
    var raw: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &raw, .{});
    const hex = std.fmt.bytesToHex(raw, .lower);
    var encoded: [71]u8 = undefined;
    @memcpy(encoded[0..7], "sha256:");
    @memcpy(encoded[7..], &hex);
    return encoded;
}

pub fn dupOpt(allocator: std.mem.Allocator, value: ?[]const u8) !?[]u8 {
    return if (value) |text| try allocator.dupe(u8, text) else null;
}

pub fn freeOpt(allocator: std.mem.Allocator, value: ?[]u8) void {
    if (value) |text| allocator.free(text);
}

pub fn replaceOpt(allocator: std.mem.Allocator, slot: *?[]u8, value: []const u8) !void {
    const replacement = try allocator.dupe(u8, value);
    freeOpt(allocator, slot.*);
    slot.* = replacement;
}

pub fn replaceNullable(allocator: std.mem.Allocator, slot: *?[]u8, value: ?[]const u8) !void {
    if (value) |text| {
        try replaceOpt(allocator, slot, text);
    } else {
        freeOpt(allocator, slot.*);
        slot.* = null;
    }
}

test "reported exit codes require the complete leading line" {
    try std.testing.expectEqual(@as(?i64, 2), reportedExitCode("Exit code 2\nboom"));
    try std.testing.expectEqual(@as(?i64, -1), reportedExitCode("Exit code -1"));
    try std.testing.expectEqual(@as(?i64, null), reportedExitCode("Exit code 2x"));
    try std.testing.expectEqual(@as(?i64, null), reportedExitCode("boom"));
}

test "claude prompts and file tools populate excerpts, file_op, and touched_paths_json" {
    const allocator = std.testing.allocator;
    const raw =
        \\{"type":"user","uuid":"u1","parentUuid":null,"sessionId":"d1000000-0000-4000-8000-000000000001","cwd":"/repo","timestamp":"2026-12-19T10:00:00Z","message":{"role":"user","content":"Inspect files"}}
        \\{"type":"assistant","uuid":"a1","parentUuid":"u1","sessionId":"d1000000-0000-4000-8000-000000000001","cwd":"/repo","timestamp":"2026-12-19T10:00:01Z","message":{"id":"m1","role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"c1","name":"Read","input":{"file_path":"/repo/a.zig"}},{"type":"tool_use","id":"c2","name":"MultiEdit","input":{"file_path":"/repo/b.zig"}},{"type":"tool_use","id":"c3","name":"Write","input":{"file_path":"/repo/c.zig"}}]}}
        \\{"type":"user","uuid":"u2","parentUuid":"a1","sessionId":"d1000000-0000-4000-8000-000000000001","cwd":"/repo","timestamp":"2026-12-19T10:00:02Z","turnOrigin":"human","message":{"role":"user","content":"Ship it"}}
        \\
    ;
    var r: std.Io.Reader = .fixed(raw);
    var trace = try core.parseSessionTraceReader(
        std.testing.io,
        allocator,
        "d1000000-0000-4000-8000-000000000001.jsonl",
        &r,
        0,
        .{},
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqualStrings("Inspect files", trace.session.first_user_prompt.?);
    try std.testing.expectEqualStrings("Ship it", trace.session.last_user_prompt.?);
    try std.testing.expectEqual(@as(usize, 3), trace.tools.items.len);
    try std.testing.expectEqual(core.FileOp.read, trace.tools.items[0].file_op.?);
    try std.testing.expectEqualStrings(
        "[\"/repo/a.zig\"]",
        trace.tools.items[0].touched_paths_json.?,
    );
    try std.testing.expectEqual(core.FileOp.edit, trace.tools.items[1].file_op.?);
    try std.testing.expectEqual(core.ToolKind.patch_apply, trace.tools.items[1].kind);
    try std.testing.expectEqual(core.FileOp.write, trace.tools.items[2].file_op.?);
}

test "Claude file path extraction propagates each allocation failure" {
    try @import("test_support").checkAllAllocationFailures(
        std.testing.allocator,
        checkClaudeFileOp,
        .{},
    );
}

test "Claude failure evidence survives projection of nested tool results" {
    const allocator = std.testing.allocator;
    const raw =
        \\{"type":"user","uuid":"r","sessionId":"s","message":{"content":[{"type":"tool_result","tool_use_id":"err","is_error":true,"content":[{"type":"text","text":"denied"}]},{"type":"tool_result","tool_use_id":"ok","content":"done"}]}}
        \\
    ;
    for ([_]bool{ false, true }) |retain| {
        var reader: std.Io.Reader = .fixed(raw);
        var trace = try core.parseSessionTraceReader(
            std.testing.io,
            allocator,
            "s.jsonl",
            &reader,
            0,
            .{ .include_tool_output_parts = retain },
        );
        defer trace.deinit(allocator);
        try std.testing.expectEqual(2, trace.tools.items.len);
        const failed = trace.tools.items[0];
        try std.testing.expect(failed.hasFailedOutputPart());
        try std.testing.expect(!trace.tools.items[1].hasFailedOutputPart());
        if (retain) {
            const parts = failed.output_parts_json.?;
            try std.testing.expect(std.mem.indexOf(u8, parts, "\"is_error\":true") != null);
        }
    }
}

fn checkClaudeFileOp(allocator: std.mem.Allocator) !void {
    var tool = core.ToolLifecycleRecord{ .path = &.{} };
    defer tool.deinit(allocator);
    try applyClaudeFileOp(allocator, &tool, "Read", "{");
    try std.testing.expectEqual(0, tool.touched_paths.items.len);
    try applyClaudeFileOp(allocator, &tool, "Read", "{\"file_path\":\"file.txt\"}");
    try std.testing.expectEqualStrings("file.txt", tool.touched_paths.items[0]);
}

test "Claude prompt excerpts use only modeled human openings in full and summary traces" {
    const allocator = std.testing.allocator;
    const raw =
        \\{"type":"user","uuid":"cmd","sessionId":"s","turnOrigin":"human","message":{"content":" <command-name>/cost</command-name>"}}
        \\{"type":"user","uuid":"u","parentUuid":"cmd","sessionId":"s","message":{"content":"First"}}
        \\{"type":"assistant","uuid":"a","parentUuid":"u","sessionId":"s","message":{"id":"m","content":"Done"}}
        \\{"type":"user","uuid":"v","parentUuid":"a","sessionId":"s","turnOrigin":"human","message":{"content":"Last"}}
        \\{"type":"user","uuid":"w","parentUuid":"v","sessionId":"s","turnOrigin":"human","message":{"content":"<command-message>cost"}}
        \\{"type":"user","uuid":"x","parentUuid":"w","sessionId":"s","turnOrigin":"human","message":{"content":"<local-command-stdout>cost"}}
        \\{"type":"user","uuid":"y","parentUuid":"x","sessionId":"s","turnOrigin":"scheduled","message":{"content":"timer"}}
        \\{"type":"user","uuid":"z","parentUuid":"y","sessionId":"s","message":{"content":"unanswered"}}
        \\{"type":"user","uuid":"inline","parentUuid":"x","sessionId":"s","isSidechain":true,"turnOrigin":"human","message":{"content":"inline"}}
        \\
    ;
    inline for (.{ core.parseSessionTraceReader, core.parseSessionSummaryTraceReader }) |parse| {
        var reader: std.Io.Reader = .fixed(raw);
        var trace = try parse(std.testing.io, allocator, "s.jsonl", &reader, 0, .{
            .include_message_bodies = false,
        });
        defer trace.deinit(allocator);
        try std.testing.expectEqualStrings("First", trace.session.first_user_prompt.?);
        try std.testing.expectEqualStrings("Last", trace.session.last_user_prompt.?);
        try std.testing.expect(!trace.session.has_non_linear_branches);
    }
}

test "Claude user and sdk origins populate visible messages and prompt excerpts" {
    const allocator = std.testing.allocator;
    const raw = "{\"type\":\"user\",\"uuid\":\"u\",\"sessionId\":\"s\"," ++
        "\"turnOrigin\":\"user\",\"message\":{\"content\":\"User request\"}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"v\",\"parentUuid\":\"u\",\"sessionId\":\"s\"," ++
        "\"turnOrigin\":\"sdk\",\"message\":{\"content\":\"SDK request\"}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"w\",\"parentUuid\":\"v\",\"sessionId\":\"s\"," ++
        "\"turnOrigin\":\"peer\",\"message\":{\"content\":\"Peer request\"}}\n";
    const parse = core.parseSessionTraceBytes;
    var trace = try parse(std.testing.io, allocator, "s.jsonl", raw, 0, .{});
    defer trace.deinit(allocator);
    try std.testing.expectEqualStrings("User request", trace.session.first_user_prompt.?);
    try std.testing.expectEqualStrings("SDK request", trace.session.last_user_prompt.?);
    try std.testing.expectEqual(3, trace.turns.items.len);
    const texts = [_][]const u8{ "User request", "SDK request", "Peer request" };
    for (trace.turns.items, texts) |turn, text| {
        try std.testing.expectEqualStrings(text, turn.user_message.?);
        try std.testing.expectEqualStrings(text, turn.user_preview.?);
    }
}

test "Claude slash command instructions survive while local commands stay hidden" {
    const allocator = std.testing.allocator;
    const review = "<command-name>/review</command-name>" ++
        "<command-args>Check auth handling</command-args>";
    const raw = "{\"type\":\"user\",\"uuid\":\"u\",\"sessionId\":\"s\"," ++
        "\"turnOrigin\":\"human\",\"message\":{\"content\":\"" ++ review ++ "\"}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"v\",\"parentUuid\":\"u\",\"sessionId\":\"s\"," ++
        "\"turnOrigin\":\"human\",\"message\":{\"content\":\"<command-name>/cost</command-name>" ++
        "<command-args></command-args>\"}}\n";
    inline for (.{ core.parseSessionTraceReader, core.parseSessionSummaryTraceReader }) |parse| {
        var reader = std.Io.Reader.fixed(raw);
        var trace = try parse(std.testing.io, allocator, "s.jsonl", &reader, 0, .{});
        defer trace.deinit(allocator);
        try std.testing.expectEqualStrings(review, trace.session.first_user_prompt.?);
        try std.testing.expectEqualStrings(review, trace.session.last_user_prompt.?);
        if (parse == core.parseSessionTraceReader) {
            try std.testing.expectEqual(2, trace.turns.items.len);
            try std.testing.expectEqualStrings(review, trace.turns.items[0].user_message.?);
            try std.testing.expectEqualStrings(review, trace.turns.items[0].user_preview.?);
            try std.testing.expect(trace.turns.items[1].user_message == null);
            try std.testing.expect(trace.turns.items[1].user_preview == null);
        }
    }
    const message = "<command-message>review</command-message><command-args>";
    try std.testing.expect(!isCommandWrapperText(message ++ " x </command-args>"));
    try std.testing.expect(isCommandWrapperText(message ++ " \t\n </command-args>"));
    try std.testing.expect(isCommandWrapperText(message ++ "unclosed"));
    try std.testing.expect(isCommandWrapperText("<local-command-stdout>" ++ review));
    try std.testing.expect(isCommandWrapperText("<local-command-caveat>" ++ review));
}

test "Claude command wrappers never populate turn messages or prompt excerpts" {
    const allocator = std.testing.allocator;
    const raw =
        \\{"type":"user","uuid":"cmd","sessionId":"s","turnOrigin":"human","message":{"content":"<command-name>/cost</command-name>"}}
        \\{"type":"user","uuid":"cav","parentUuid":"cmd","sessionId":"s","turnOrigin":"human","message":{"content":"<local-command-caveat>Caveat</local-command-caveat>"}}
        \\{"type":"user","uuid":"out","parentUuid":"cav","sessionId":"s","turnOrigin":"sdk","message":{"content":"<local-command-stdout>cost</local-command-stdout>"}}
        \\{"type":"user","uuid":"u","parentUuid":"out","sessionId":"s","turnOrigin":"human","message":{"content":"Real prompt"}}
        \\{"type":"assistant","uuid":"a","parentUuid":"u","sessionId":"s","message":{"id":"m","content":"Done"}}
        \\
    ;
    var reader: std.Io.Reader = .fixed(raw);
    var trace = try core.parseSessionTraceReader(
        std.testing.io,
        allocator,
        "s.jsonl",
        &reader,
        0,
        .{},
    );
    defer trace.deinit(allocator);
    var prompts: usize = 0;
    for (trace.turns.items) |turn| {
        const message = turn.user_message orelse continue;
        try std.testing.expectEqualStrings("Real prompt", message);
        try std.testing.expectEqualStrings("Real prompt", turn.user_preview.?);
        prompts += 1;
    }
    try std.testing.expectEqual(1, prompts);
    try std.testing.expectEqualStrings("Real prompt", trace.session.first_user_prompt.?);
    try std.testing.expectEqualStrings("Real prompt", trace.session.last_user_prompt.?);
}

test "Claude active ancestry distinguishes divergent turns and sibling responses" {
    const allocator = std.testing.allocator;
    const prompt =
        \\{"type":"user","uuid":"u","sessionId":"s","turnOrigin":"human","message":{"content":"First"}}
        \\
    ;
    const branches = [_][]const u8{
        prompt ++
            \\{"type":"user","uuid":"old","parentUuid":"u","sessionId":"s","turnOrigin":"human","message":{"content":"Old"}}
            \\{"type":"user","uuid":"new","parentUuid":"u","sessionId":"s","turnOrigin":"human","message":{"content":"New"}}
        ,
        prompt ++
            \\{"type":"assistant","uuid":"a","parentUuid":"u","sessionId":"s","message":{"id":"m","content":"Old"}}
            \\{"type":"assistant","uuid":"b","parentUuid":"u","sessionId":"s","message":{"id":"n","content":"New"}}
        ,
    };
    for (branches, [_]usize{ 3, 1 }) |raw, expected| {
        var reader: std.Io.Reader = .fixed(raw);
        var trace = try core.parseSessionTraceReader(
            std.testing.io,
            allocator,
            "s.jsonl",
            &reader,
            0,
            .{},
        );
        defer trace.deinit(allocator);
        try std.testing.expect(trace.session.has_non_linear_branches);
        try std.testing.expectEqual(expected, trace.turns.items.len);
        for (trace.turns.items, 0..) |turn, index| {
            try std.testing.expectEqual(index != 1, turn.is_active_branch.?);
        }
    }
}

pub fn isPrefixSeed(root: std.json.ObjectMap) bool {
    const kind = Kind.fromType(stringField(root, "type"));
    return kind.isConversation() and stringField(root, "sessionId") != null and
        stringField(root, "cwd") != null and stringField(root, "timestamp") != null;
}

fn fastContentDigest(bytes: []const u8) [16]u8 {
    var out: [16]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], std.hash.Wyhash.hash(0, bytes), .little);
    std.mem.writeInt(u64, out[8..16], std.hash.Wyhash.hash(0x9e3779b97f4a7c15, bytes), .little);
    return out;
}

const HashFrame = union(enum) {
    array: struct {
        items: []const std.json.Value,
        idx: usize,
    },
    object: struct {
        keys: []const []const u8,
        vals: []const std.json.Value,
        idx: usize,
    },
};

const block_hash_inline_depth: usize = 256;

const HashStack = struct {
    inline_frames: [block_hash_inline_depth]HashFrame = undefined,
    overflow: std.ArrayList(HashFrame) = .empty,
    len: usize = 0,

    fn deinit(self: *HashStack, allocator: std.mem.Allocator) void {
        self.overflow.deinit(allocator);
    }

    fn push(self: *HashStack, allocator: std.mem.Allocator, frame: HashFrame) !void {
        if (self.len < block_hash_inline_depth) {
            self.inline_frames[self.len] = frame;
        } else {
            try self.overflow.append(allocator, frame);
        }
        self.len += 1;
    }

    fn top(self: *HashStack) *HashFrame {
        std.debug.assert(self.len > 0);
        const idx = self.len - 1;
        return if (idx < block_hash_inline_depth)
            &self.inline_frames[idx]
        else
            &self.overflow.items[idx - block_hash_inline_depth];
    }

    fn pop(self: *HashStack) void {
        std.debug.assert(self.len > 0);
        if (self.len > block_hash_inline_depth) _ = self.overflow.pop();
        self.len -= 1;
    }
};

fn updateHashLen(h1: *std.hash.Wyhash, h2: *std.hash.Wyhash, tag: u8, bytes: []const u8) void {
    var header: [9]u8 = undefined;
    header[0] = tag;
    std.mem.writeInt(u64, header[1..9], @intCast(bytes.len), .little);
    h1.update(&header);
    h1.update(bytes);
    h2.update(&header);
    h2.update(bytes);
}

fn updateHashTag(h1: *std.hash.Wyhash, h2: *std.hash.Wyhash, tag: u8, payload: []const u8) void {
    h1.update(&.{tag});
    h1.update(payload);
    h2.update(&.{tag});
    h2.update(payload);
}

fn blockIdentity(allocator: std.mem.Allocator, item: std.json.Value) ![16]u8 {
    var h1 = std.hash.Wyhash.init(0);
    var h2 = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
    var stack = HashStack{};
    defer stack.deinit(allocator);
    var cur_opt: ?std.json.Value = item;
    while (cur_opt) |cur| {
        if (try hashJsonValueOrEnter(allocator, &h1, &h2, &stack, cur)) |child| {
            cur_opt = child;
            continue;
        }
        cur_opt = advanceHashStack(&h1, &h2, &stack);
    }
    var out: [16]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], h1.final(), .little);
    std.mem.writeInt(u64, out[8..16], h2.final(), .little);
    return out;
}

fn hashJsonValueOrEnter(
    allocator: std.mem.Allocator,
    h1: *std.hash.Wyhash,
    h2: *std.hash.Wyhash,
    stack: *HashStack,
    val: std.json.Value,
) !?std.json.Value {
    switch (val) {
        .null => updateHashTag(h1, h2, 'N', &.{}),
        .bool => |b| updateHashTag(h1, h2, if (b) 'T' else 'F', &.{}),
        .integer => |n| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(i64, &buf, n, .little);
            updateHashTag(h1, h2, 'I', &buf);
        },
        .float => |f| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @bitCast(f), .little);
            updateHashTag(h1, h2, 'D', &buf);
        },
        .number_string => |s| updateHashLen(h1, h2, 'R', s),
        .string => |s| updateHashLen(h1, h2, 'S', s),
        .array => |arr| {
            updateHashTag(h1, h2, '[', &.{});
            if (arr.items.len == 0) {
                updateHashTag(h1, h2, ']', &.{});
                return null;
            }
            try stack.push(allocator, .{ .array = .{ .items = arr.items, .idx = 1 } });
            return arr.items[0];
        },
        .object => |obj| {
            updateHashTag(h1, h2, '{', &.{});
            const keys = obj.keys();
            const vals = obj.values();
            if (keys.len == 0) {
                updateHashTag(h1, h2, '}', &.{});
                return null;
            }
            updateHashLen(h1, h2, 'K', keys[0]);
            try stack.push(allocator, .{ .object = .{ .keys = keys, .vals = vals, .idx = 1 } });
            return vals[0];
        },
    }
    return null;
}

fn advanceHashStack(
    h1: *std.hash.Wyhash,
    h2: *std.hash.Wyhash,
    stack: *HashStack,
) ?std.json.Value {
    while (stack.len > 0) {
        switch (stack.top().*) {
            .array => |*arr| {
                if (arr.idx < arr.items.len) {
                    const next = arr.items[arr.idx];
                    arr.idx += 1;
                    return next;
                }
                updateHashTag(h1, h2, ']', &.{});
                stack.pop();
            },
            .object => |*obj| {
                if (obj.idx < obj.keys.len) {
                    updateHashLen(h1, h2, 'K', obj.keys[obj.idx]);
                    const next = obj.vals[obj.idx];
                    obj.idx += 1;
                    return next;
                }
                updateHashTag(h1, h2, '}', &.{});
                stack.pop();
            },
        }
    }
    return null;
}

fn makeWideArrayValue(allocator: std.mem.Allocator, len: usize, tail: i64) !std.json.Value {
    var arr = std.json.Array.init(allocator);
    try arr.ensureTotalCapacity(len);
    for (0..len - 1) |i| arr.appendAssumeCapacity(.{ .integer = @intCast(i) });
    arr.appendAssumeCapacity(.{ .integer = tail });
    return .{ .array = arr };
}

fn makeWideObjectValue(allocator: std.mem.Allocator, len: usize, tail: i64) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.ensureTotalCapacity(allocator, len);
    for (0..len) |i| {
        const key = try std.fmt.allocPrint(allocator, "k{d}", .{i});
        const v: i64 = if (i + 1 == len) tail else @intCast(i);
        obj.putAssumeCapacity(key, .{ .integer = v });
    }
    return .{ .object = obj };
}

fn makeDeepNestedValue(allocator: std.mem.Allocator, depth: usize, leaf: i64) !std.json.Value {
    var cur: std.json.Value = .{ .integer = leaf };
    for (0..depth) |_| {
        var arr = std.json.Array.init(allocator);
        try arr.append(cur);
        cur = .{ .array = arr };
    }
    return cur;
}

test "blockIdentity hashes complete wide arrays, wide objects, and deep nesting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const arr_a = try makeWideArrayValue(a, 4100, 1);
    const arr_b = try makeWideArrayValue(a, 4100, 2);
    const arr_a2 = try makeWideArrayValue(a, 4100, 1);
    const arr_id_a = try blockIdentity(a, arr_a);
    const arr_id_b = try blockIdentity(a, arr_b);
    const arr_id_a2 = try blockIdentity(a, arr_a2);
    try std.testing.expectEqualSlices(u8, &arr_id_a, &arr_id_a2);
    try std.testing.expect(!std.mem.eql(u8, &arr_id_a, &arr_id_b));

    const obj_a = try makeWideObjectValue(a, 2100, 10);
    const obj_b = try makeWideObjectValue(a, 2100, 20);
    const obj_a2 = try makeWideObjectValue(a, 2100, 10);
    const obj_id_a = try blockIdentity(a, obj_a);
    const obj_id_b = try blockIdentity(a, obj_b);
    const obj_id_a2 = try blockIdentity(a, obj_a2);
    try std.testing.expectEqualSlices(u8, &obj_id_a, &obj_id_a2);
    try std.testing.expect(!std.mem.eql(u8, &obj_id_a, &obj_id_b));

    const deep_a = try makeDeepNestedValue(a, 300, 1);
    const deep_b = try makeDeepNestedValue(a, 300, 2);
    const deep_a2 = try makeDeepNestedValue(a, 300, 1);
    const deep_id_a = try blockIdentity(a, deep_a);
    const deep_id_b = try blockIdentity(a, deep_b);
    const deep_id_a2 = try blockIdentity(a, deep_a2);
    try std.testing.expectEqualSlices(u8, &deep_id_a, &deep_id_a2);
    try std.testing.expect(!std.mem.eql(u8, &deep_id_a, &deep_id_b));

    const blocks_a = [_]Block{.{ .kind = .text, .text = "ok", .identity = arr_id_a }};
    const blocks_b = [_]Block{.{ .kind = .text, .text = "ok", .identity = arr_id_b }};
    const recs_conflict = [_]Record{
        .{ .line = 1, .end_offset = 10, .kind = .assistant, .block_index = 0, .blocks = &blocks_a },
        .{ .line = 2, .end_offset = 20, .kind = .assistant, .block_index = 0, .blocks = &blocks_b },
    };
    const recs_same = [_]Record{
        .{ .line = 1, .end_offset = 10, .kind = .assistant, .block_index = 0, .blocks = &blocks_a },
        .{ .line = 2, .end_offset = 20, .kind = .assistant, .block_index = 0, .blocks = &blocks_a },
    };
    const lines = [_]u32{ 0, 1 };
    try std.testing.expect((try turns_mod.assemble(a, &recs_conflict, &lines)) == null);
    try std.testing.expectEqualStrings("ok", (try turns_mod.assemble(a, &recs_same, &lines)).?);
}
