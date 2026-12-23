const std = @import("std");
const claude_parser = @import("claude_parser.zig");
const core = @import("root.zig");
const fast_json = @import("fast_json.zig");
const iso_time = @import("iso_time.zig");

const stringField = claude_parser.stringField;
const objectField = claude_parser.objectField;
const valueObject = claude_parser.valueObject;
const valueArray = claude_parser.valueArray;
const dupOpt = claude_parser.dupOpt;
const freeOpt = claude_parser.freeOpt;
const replaceOpt = claude_parser.replaceOpt;

const NoProcessResult = struct {};
const no_process_results: []const NoProcessResult = &.{};

fn fileOperation(name: []const u8) ?core.FileOp {
    if (claude_parser.oneOf(name, &.{ "read_file", "view_file" })) return .read;
    if (claude_parser.oneOf(name, &.{ "write_file", "write_to_file" })) return .write;
    if (claude_parser.oneOf(name, &.{
        "edit_file",
        "replace_file_content",
        "multi_replace_file_content",
    })) return .edit;
    return null;
}

pub fn toolKind(name: []const u8, args: ?std.json.ObjectMap) core.ToolKind {
    if (std.mem.eql(u8, name, "run_command")) return .exec_command;
    if (fileOperation(name)) |op| {
        if (op != .read) return .patch_apply;
    }
    if (std.mem.eql(u8, name, "invoke_subagent")) return .spawn_agent;
    if (std.mem.eql(u8, name, "swarm")) {
        const action = if (args) |map| stringField(map, "action") else null;
        if (claude_parser.eql(action, "add")) return .spawn_agent;
        if (claude_parser.eql(action, "kill")) return .close_agent;
        return .unknown;
    }
    if (std.mem.eql(u8, name, "manage_subagents") or std.mem.eql(u8, name, "manage_task")) {
        const action = if (args) |map| stringField(map, "Action") else null;
        if (claude_parser.eql(action, "kill") or claude_parser.eql(action, "kill_all")) {
            return .close_agent;
        }
        return .wait_agent;
    }
    if (std.mem.eql(u8, name, "search_web")) return .web_search;
    if (std.mem.startsWith(u8, name, "mcp_") or std.mem.startsWith(u8, name, "mcp__")) {
        return .mcp_tool;
    }
    return .unknown;
}

pub const GenericEnvelope = struct {
    created_at: ?[]const u8 = null,
    completed_at: ?[]const u8 = null,
    body: []const u8,
};

pub fn parseGenericEnvelope(content: []const u8) GenericEnvelope {
    var rest = content;
    var created: ?[]const u8 = null;
    var completed: ?[]const u8 = null;
    const created_prefix = "Created At: ";
    if (std.mem.startsWith(u8, rest, created_prefix)) {
        const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const candidate = std.mem.trimEnd(u8, rest[created_prefix.len..line_end], "\r");
        if (iso_time.parseIsoTimestampMillis(candidate) != null) {
            created = candidate;
            rest = if (line_end < rest.len) rest[line_end + 1 ..] else "";
        }
    }
    const completed_prefix = "Completed At: ";
    if (std.mem.startsWith(u8, rest, completed_prefix)) {
        const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const candidate = std.mem.trimEnd(u8, rest[completed_prefix.len..line_end], "\r");
        if (iso_time.parseIsoTimestampMillis(candidate) != null) {
            completed = candidate;
            rest = if (line_end < rest.len) rest[line_end + 1 ..] else "";
        }
    }
    return .{
        .created_at = created,
        .completed_at = completed,
        .body = rest,
    };
}

pub const CommandOutput = struct {
    exit_code: ?i64 = null,
    output_text: []const u8,
};

fn skipCommandBanner(body: []const u8) []const u8 {
    const trunc_prefix = "The tool's output was truncated";
    if (!std.mem.startsWith(u8, body, trunc_prefix)) return body;
    const window = body[0..@min(body.len, 512)];
    const marker = "truncated:\n";
    if (std.mem.indexOf(u8, window, marker)) |idx| {
        return body[idx + marker.len ..];
    }
    const marker_crlf = "truncated:\r\n";
    if (std.mem.indexOf(u8, window, marker_crlf)) |idx| {
        return body[idx + marker_crlf.len ..];
    }
    return body;
}

pub fn unwrapCommandOutput(body: []const u8) CommandOutput {
    const cmd_slice = skipCommandBanner(body);
    const prefix = "Command exited with code ";
    if (!std.mem.startsWith(u8, cmd_slice, prefix)) {
        return .{ .exit_code = null, .output_text = body };
    }
    const header_end = std.mem.indexOfScalar(u8, cmd_slice, '\n') orelse cmd_slice.len;
    const after = cmd_slice[prefix.len..header_end];
    const code_end = std.mem.indexOfAny(u8, after, ".\r\n") orelse after.len;
    const exit_code = std.fmt.parseInt(i64, after[0..code_end], 10) catch null;
    if (header_end >= cmd_slice.len) {
        return .{ .exit_code = exit_code, .output_text = body };
    }
    var rest = cmd_slice[header_end + 1 ..];
    if (std.mem.startsWith(u8, rest, "\r\n")) {
        rest = rest[2..];
    } else if (std.mem.startsWith(u8, rest, "\n")) {
        rest = rest[1..];
    }
    const label = "Command output:";
    if (std.mem.startsWith(u8, rest, label)) {
        const after_label = rest[label.len..];
        if (std.mem.startsWith(u8, after_label, "\r\n")) {
            return .{ .exit_code = exit_code, .output_text = after_label[2..] };
        }
        if (std.mem.startsWith(u8, after_label, "\n")) {
            return .{ .exit_code = exit_code, .output_text = after_label[1..] };
        }
    }
    return .{ .exit_code = exit_code, .output_text = body };
}

pub const SpawnResult = struct {
    conversation_id: []u8,
    workspace_uri: ?[]u8 = null,

    pub fn deinit(self: *SpawnResult, allocator: std.mem.Allocator) void {
        allocator.free(self.conversation_id);
        freeOpt(allocator, self.workspace_uri);
        self.* = undefined;
    }
};

fn extractFirstJsonObject(input: []const u8) ?[]const u8 {
    if (input.len == 0 or input[0] != '{') return null;
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (input, 0..) |ch, idx| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_string = false;
            }
            continue;
        }
        if (ch == '"') {
            in_string = true;
        } else if (ch == '{') {
            depth += 1;
        } else if (ch == '}') {
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) {
                const suffix = std.mem.trimStart(u8, input[idx + 1 ..], " \t\r");
                if (suffix.len != 0 and suffix[0] != '\n') return null;
                return input[0 .. idx + 1];
            }
        }
    }
    return null;
}

pub fn parseSpawnOutputAlloc(allocator: std.mem.Allocator, body: []const u8) !?SpawnResult {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    const header = "Created the following subagent:";
    const json_slice = if (std.mem.startsWith(u8, trimmed, header)) framed: {
        const rest = std.mem.trimStart(u8, trimmed[header.len..], " \t\r");
        if (rest.len == 0 or rest[0] != '\n') return null;
        break :framed extractFirstJsonObject(std.mem.trimStart(u8, rest, " \t\r\n")) orelse
            return null;
    } else trimmed;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_slice, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
    defer parsed.deinit();
    const obj = valueObject(parsed.value) orelse return null;
    const cid = stringField(obj, "conversationId") orelse return null;
    if (!claude_parser.isUuid(cid)) return null;
    var uri: ?[]u8 = null;
    errdefer freeOpt(allocator, uri);
    if (obj.get("workspaceUris")) |raw_uris| {
        if (valueArray(raw_uris)) |arr| {
            if (arr.items.len > 0) {
                switch (arr.items[0]) {
                    .string => |text| if (text.len > 0) {
                        uri = try allocator.dupe(u8, text);
                    },
                    else => {},
                }
            }
        }
    }
    return .{
        .conversation_id = try allocator.dupe(u8, cid),
        .workspace_uri = uri,
    };
}

pub const BatchStart = struct {
    text: []u8,
    millis: ?i64,
    references: usize = 1,

    fn create(allocator: std.mem.Allocator, text: []const u8) !*BatchStart {
        const start = try allocator.create(BatchStart);
        errdefer allocator.destroy(start);
        start.* = .{
            .text = try allocator.dupe(u8, text),
            .millis = iso_time.parseIsoTimestampMillis(text),
        };
        return start;
    }

    fn retain(self: *BatchStart) *BatchStart {
        self.references += 1;
        return self;
    }

    pub fn releaseText(batch: ?*BatchStart, allocator: std.mem.Allocator, text: ?[]u8) void {
        const start = batch orelse return freeOpt(allocator, text);
        std.debug.assert(text.?.ptr == start.text.ptr);
        start.release(allocator);
    }

    fn release(self: *BatchStart, allocator: std.mem.Allocator) void {
        self.references -= 1;
        if (self.references != 0) return;
        allocator.free(self.text);
        allocator.destroy(self);
    }
};

pub const PendingSpawn = struct {
    call_id: []u8,
    turn_pos: ?usize = null,
    role: ?[]u8 = null,
    type_name: ?[]u8 = null,
    model: ?[]u8 = null,
    inherits_workspace: bool = true,

    fn deinit(self: *PendingSpawn, allocator: std.mem.Allocator) void {
        allocator.free(self.call_id);
        freeOpt(allocator, self.role);
        freeOpt(allocator, self.type_name);
        freeOpt(allocator, self.model);
    }
};

pub const SpawnedChild = struct {
    conversation_id: []u8,
    call_id: []u8,
    turn_pos: ?usize = null,
    role: ?[]u8 = null,
    type_name: ?[]u8 = null,
    model: ?[]u8 = null,
    spawned_at: ?[]u8 = null,
    batch_start: ?*BatchStart = null,
    workspace_uri: ?[]u8 = null,
    inherits_workspace: bool = true,

    pub fn deinit(self: *SpawnedChild, allocator: std.mem.Allocator) void {
        allocator.free(self.conversation_id);
        allocator.free(self.call_id);
        freeOpt(allocator, self.role);
        freeOpt(allocator, self.type_name);
        freeOpt(allocator, self.model);
        BatchStart.releaseText(self.batch_start, allocator, self.spawned_at);
        freeOpt(allocator, self.workspace_uri);
    }
};

const PendingCall = struct {
    ordinal: usize,
    tool_offset: ?usize = null,
    spawn: ?PendingSpawn = null,

    fn deinit(self: *PendingCall, allocator: std.mem.Allocator) void {
        if (self.spawn) |*s| s.deinit(allocator);
    }
};

pub const Queue = struct {
    allocator: std.mem.Allocator,
    trace: *core.CanonicalSessionTrace,
    options: core.TraceParseOptions,
    summary: bool,
    pending: std.ArrayList(PendingCall) = .empty,
    pending_head: usize = 0,
    result_ordinal: usize = 0,
    retained_in_batch: usize = 0,
    batch_start: ?*BatchStart = null,
    spawned: std.ArrayList(SpawnedChild) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        trace: *core.CanonicalSessionTrace,
        options: core.TraceParseOptions,
        summary: bool,
    ) Queue {
        return .{
            .allocator = allocator,
            .trace = trace,
            .options = options,
            .summary = summary,
        };
    }

    pub fn deinit(self: *Queue) void {
        self.expirePending();
        self.pending.deinit(self.allocator);
        for (self.spawned.items) |*item| item.deinit(self.allocator);
        self.spawned.deinit(self.allocator);
    }

    pub fn declareBatch(
        self: *Queue,
        step_index: i64,
        line_number: usize,
        timestamp: ?[]const u8,
        turn_pos: ?usize,
        tool_calls: []const std.json.Value,
    ) !void {
        std.debug.assert(self.pending.items.len == 0 and self.batch_start == null);
        if (!self.summary and timestamp != null) {
            self.batch_start = try BatchStart.create(self.allocator, timestamp.?);
        }
        for (tool_calls, 0..) |raw_call, ordinal| {
            const call_obj = valueObject(raw_call) orelse continue;
            const name = stringField(call_obj, "name") orelse "unknown";
            const is_spawn = std.mem.eql(u8, name, "invoke_subagent");
            if (self.summary and !is_spawn) continue;
            const call_id = try std.fmt.allocPrint(
                self.allocator,
                "step-{d}:call-{d}",
                .{ step_index, ordinal },
            );
            defer self.allocator.free(call_id);
            var pending = PendingCall{ .ordinal = ordinal };
            errdefer pending.deinit(self.allocator);
            if (is_spawn) {
                pending.spawn = try self.buildPendingSpawn(call_id, turn_pos, call_obj);
            }
            if (!self.summary) {
                pending.tool_offset = try self.appendDeclaredTool(
                    call_id,
                    name,
                    objectField(call_obj, "args"),
                    line_number,
                    turn_pos,
                );
            }
            try self.pending.append(self.allocator, pending);
        }
    }

    fn takeNext(self: *Queue) ?PendingCall {
        if (self.pending_head == self.pending.items.len) return null;
        const pending = self.pending.items[self.pending_head];
        std.debug.assert(self.result_ordinal <= pending.ordinal);
        defer self.result_ordinal += 1;
        if (self.result_ordinal != pending.ordinal) return null;
        self.pending_head += 1;
        return pending;
    }

    pub fn rejectNext(self: *Queue) void {
        var pending = self.takeNext() orelse return;
        pending.deinit(self.allocator);
    }

    pub fn finalizeNext(
        self: *Queue,
        step_index: i64,
        line_number: usize,
        timestamp: ?[]const u8,
        status: []const u8,
        content: ?[]const u8,
        err_text: ?[]const u8,
        turn_pos: ?usize,
        occurrence_index: ?usize,
    ) !void {
        const envelope: ?GenericEnvelope = if (content) |raw|
            parseGenericEnvelope(raw)
        else
            null;
        if (self.takeNext()) |call| {
            var pending = call;
            defer pending.deinit(self.allocator);
            if (std.mem.eql(u8, status, "DONE")) {
                if (envelope) |env| {
                    if (pending.spawn) |*spawn| {
                        try self.recordSpawnIfPresent(spawn, env.body, env.created_at);
                    }
                }
            }
            if (pending.tool_offset) |offset| {
                const batch_start = self.trace.tools.items.len - self.retained_in_batch;
                try self.applyResultToTool(
                    &self.trace.tools.items[batch_start + offset],
                    line_number,
                    timestamp,
                    status,
                    envelope,
                    err_text,
                    occurrence_index,
                );
            }
            return;
        }
        if (self.summary) return;
        const inferred_id = try std.fmt.allocPrint(
            self.allocator,
            "step-{d}:inferred",
            .{step_index},
        );
        defer self.allocator.free(inferred_id);
        var tool = try self.buildInferredToolWithIdAlloc(
            inferred_id,
            line_number,
            timestamp,
            status,
            envelope,
            err_text,
            turn_pos,
            occurrence_index,
        );
        var owned = true;
        errdefer if (owned) tool.deinit(self.allocator);
        try self.trace.tools.append(self.allocator, tool);
        owned = false;
        if (turn_pos) |pos| self.trace.turns.items[pos].tool_count += 1;
        _ = try self.retainAppended(inferred_id);
    }

    pub fn buildInferredToolAlloc(
        self: *Queue,
        step_index: i64,
        line_number: usize,
        timestamp: ?[]const u8,
        status: []const u8,
        content: ?[]const u8,
        err_text: ?[]const u8,
        turn_pos: ?usize,
        occurrence_index: ?usize,
    ) !?core.ToolLifecycleRecord {
        if (self.summary) return null;
        const envelope: ?GenericEnvelope = if (content) |raw|
            parseGenericEnvelope(raw)
        else
            null;
        const inferred_id = try std.fmt.allocPrint(
            self.allocator,
            "step-{d}:inferred",
            .{step_index},
        );
        defer self.allocator.free(inferred_id);
        return try self.buildInferredToolWithIdAlloc(
            inferred_id,
            line_number,
            timestamp,
            status,
            envelope,
            err_text,
            turn_pos,
            occurrence_index,
        );
    }

    fn buildInferredToolWithIdAlloc(
        self: *Queue,
        inferred_id: []const u8,
        line_number: usize,
        timestamp: ?[]const u8,
        status: []const u8,
        envelope: ?GenericEnvelope,
        err_text: ?[]const u8,
        turn_pos: ?usize,
        occurrence_index: ?usize,
    ) !core.ToolLifecycleRecord {
        var tool = try self.newToolRecord(inferred_id, turn_pos);
        errdefer tool.deinit(self.allocator);
        tool.lifecycle_status = .inferred;
        try self.applyResultToTool(
            &tool,
            line_number,
            timestamp,
            status,
            envelope,
            err_text,
            occurrence_index,
        );
        return tool;
    }

    pub fn finish(self: *Queue) !void {
        self.expirePending();
        if (self.summary) return;
        for (self.trace.tools.items) |*tool| {
            if (tool.lifecycle_status == .declared) tool.lifecycle_status = .unresolved;
            try core.finishToolOutputParts(self.allocator, tool);
        }
    }

    pub fn expirePending(self: *Queue) void {
        for (self.pending.items[self.pending_head..]) |*item| item.deinit(self.allocator);
        self.pending.clearRetainingCapacity();
        if (self.batch_start) |start| start.release(self.allocator);
        self.batch_start = null;
        self.pending_head = 0;
        self.result_ordinal = 0;
        self.retained_in_batch = 0;
    }

    fn buildPendingSpawn(
        self: *Queue,
        call_id: []const u8,
        turn_pos: ?usize,
        call: std.json.ObjectMap,
    ) !PendingSpawn {
        const args = objectField(call, "args");
        const inherits = if (args) |m|
            !m.contains("Workspace") or
                claude_parser.oneOf(stringField(m, "Workspace") orelse "", &.{ "inherit", "share" })
        else
            !call.contains("args");
        var pending = PendingSpawn{
            .call_id = try self.allocator.dupe(u8, call_id),
            .turn_pos = turn_pos,
            .inherits_workspace = inherits,
        };
        errdefer pending.deinit(self.allocator);
        if (args) |m| {
            pending.role = try dupOpt(self.allocator, stringField(m, "Role"));
            pending.type_name = try dupOpt(self.allocator, stringField(m, "TypeName"));
            pending.model = try dupOpt(self.allocator, stringField(m, "Model"));
        }
        return pending;
    }

    fn recordSpawnIfPresent(
        self: *Queue,
        pending: *const PendingSpawn,
        body: []const u8,
        created_at: ?[]const u8,
    ) !void {
        var parsed = (try parseSpawnOutputAlloc(self.allocator, body)) orelse return;
        defer parsed.deinit(self.allocator);
        const conv_copy = try self.allocator.dupe(u8, parsed.conversation_id);
        const call_copy = self.allocator.dupe(u8, pending.call_id) catch |err| {
            self.allocator.free(conv_copy);
            return err;
        };
        var child = SpawnedChild{
            .conversation_id = conv_copy,
            .call_id = call_copy,
            .turn_pos = pending.turn_pos,
            .inherits_workspace = pending.inherits_workspace,
        };
        errdefer child.deinit(self.allocator);
        child.role = try dupOpt(self.allocator, pending.role);
        child.type_name = try dupOpt(self.allocator, pending.type_name);
        child.model = try dupOpt(self.allocator, pending.model);
        if (!self.summary and self.options.include_session_edges) {
            if (created_at) |ts| {
                child.spawned_at = try self.allocator.dupe(u8, ts);
            } else if (self.batch_start) |start| {
                child.batch_start = start.retain();
                child.spawned_at = start.text;
            }
        }
        child.workspace_uri = try dupOpt(self.allocator, parsed.workspace_uri);
        try self.spawned.append(self.allocator, child);
    }

    fn newToolRecord(
        self: *Queue,
        call_id: []const u8,
        turn_pos: ?usize,
    ) !core.ToolLifecycleRecord {
        const path = try self.allocator.dupe(u8, self.trace.session.path);
        var tool = core.ToolLifecycleRecord{ .path = path };
        errdefer tool.deinit(self.allocator);
        tool.session_id = try dupOpt(self.allocator, self.trace.session.session_id);
        tool.call_id = try self.allocator.dupe(u8, call_id);
        if (turn_pos) |pos| {
            const owner = self.trace.turns.items[pos];
            tool.turn_index = owner.turn_index;
            tool.turn_id = try self.allocator.dupe(u8, owner.turn_id);
        }
        return tool;
    }

    fn appendDeclaredTool(
        self: *Queue,
        call_id: []const u8,
        name: []const u8,
        args: ?std.json.ObjectMap,
        line_number: usize,
        turn_pos: ?usize,
    ) !?usize {
        var tool = try self.newToolRecord(call_id, turn_pos);
        var owned = true;
        errdefer if (owned) tool.deinit(self.allocator);
        tool.tool_name = try self.allocator.dupe(u8, name);
        tool.kind = toolKind(name, args);
        tool.file_op = fileOperation(name);
        tool.namespace = try core.namespaceFromName(self.allocator, name);
        if (args) |map| {
            tool.arguments_json = try fast_json.stringifyValueAlloc(
                self.allocator,
                .{ .object = map },
            );
            try self.populateToolRequestFields(&tool, name, map);
        }
        if (self.batch_start) |start| {
            tool.batch_start = start.retain();
            tool.started_at = start.text;
        }
        tool.lifecycle_status = .declared;
        tool.declared_line = @intCast(line_number);
        try self.trace.tools.append(self.allocator, tool);
        owned = false;
        if (turn_pos) |pos| self.trace.turns.items[pos].tool_count += 1;
        return self.retainAppended(call_id);
    }

    fn retainAppended(self: *Queue, call_id: []const u8) !?usize {
        try core.retainNewestTools(self.allocator, self.trace, self.options.max_tools);
        if (self.trace.omitted_tool_call_ids.contains(call_id)) return null;
        self.retained_in_batch += 1;
        return self.retained_in_batch - 1;
    }

    fn populateToolRequestFields(
        self: *Queue,
        tool: *core.ToolLifecycleRecord,
        name: []const u8,
        args: std.json.ObjectMap,
    ) !void {
        if (std.mem.eql(u8, name, "run_command")) {
            tool.command_text = try dupOpt(self.allocator, stringField(args, "CommandLine"));
            return;
        }
        if (std.mem.eql(u8, name, "invoke_subagent")) {
            tool.input_text = try dupOpt(self.allocator, stringField(args, "Prompt"));
            return;
        }
        if (std.mem.eql(u8, name, "swarm")) {
            tool.input_text = try dupOpt(self.allocator, stringField(args, "brief"));
            return;
        }
        if (std.mem.eql(u8, name, "search_web")) {
            tool.web_query = try dupOpt(self.allocator, stringField(args, "query"));
            return;
        }
        if (tool.file_op != null) {
            if (stringField(args, "Path") orelse stringField(args, "TargetFile") orelse
                stringField(args, "AbsolutePath") orelse stringField(args, "path")) |path|
            {
                try core.appendUniquePath(self.allocator, &tool.touched_paths, path);
            }
        }
    }

    fn applyToolTiming(
        self: *Queue,
        tool: *core.ToolLifecycleRecord,
        created: ?[]const u8,
        completed: ?[]const u8,
    ) !void {
        if (created) |ts| {
            const value = try self.allocator.dupe(u8, ts);
            BatchStart.releaseText(tool.batch_start, self.allocator, tool.started_at);
            tool.batch_start = null;
            tool.started_at = value;
        }
        const end = completed orelse return;
        try replaceOpt(self.allocator, &tool.completed_at, end);
        const start_ms = if (tool.batch_start) |start|
            start.millis
        else
            iso_time.parseIsoTimestampMillis(tool.started_at orelse return);
        const end_ms = iso_time.parseIsoTimestampMillis(end) orelse return;
        tool.duration_ms = @max(@as(i64, 0), end_ms - (start_ms orelse return));
    }

    fn applyResultToTool(
        self: *Queue,
        tool: *core.ToolLifecycleRecord,
        line_number: usize,
        timestamp: ?[]const u8,
        status: []const u8,
        envelope: ?GenericEnvelope,
        err_text: ?[]const u8,
        occurrence_index: ?usize,
    ) !void {
        tool.finalized_line = @intCast(line_number);
        const env_created = if (envelope) |env| env.created_at else null;
        const env_completed = if (envelope) |env| env.completed_at else null;
        const env_body: ?[]const u8 = if (envelope) |env| env.body else null;
        const is_running = std.mem.eql(u8, status, "RUNNING");
        const end = if (is_running) null else env_completed orelse timestamp;
        try self.applyToolTiming(tool, env_created, end);
        const is_error_status = std.mem.eql(u8, status, "ERROR") or
            std.mem.eql(u8, status, "CANCELED");
        if (is_error_status) {
            tool.lifecycle_status = .failed;
            if (err_text orelse env_body) |text| {
                try replaceOpt(self.allocator, &tool.output_text, text);
            }
        } else if (is_running or !std.mem.eql(u8, status, "DONE")) {
            tool.lifecycle_status = .unresolved;
            if (env_body) |body| {
                if (body.len > 0) try replaceOpt(self.allocator, &tool.output_text, body);
            }
        } else {
            if (tool.lifecycle_status != .inferred) tool.lifecycle_status = .completed;
            if (env_body) |body| {
                if (claude_parser.eql(tool.tool_name, "run_command")) {
                    const unwrapped = unwrapCommandOutput(body);
                    tool.exit_code = unwrapped.exit_code;
                    const failed = (unwrapped.exit_code orelse 0) != 0;
                    if (tool.lifecycle_status != .inferred and failed) {
                        tool.lifecycle_status = .failed;
                    }
                    try replaceOpt(self.allocator, &tool.output_text, unwrapped.output_text);
                } else {
                    try replaceOpt(self.allocator, &tool.output_text, body);
                }
            }
        }
        if (!self.options.include_tool_output_parts) return;
        const use_err = is_error_status and err_text != null;
        const part_text = if (use_err) err_text.? else (env_body orelse return);
        try self.appendOutputPart(
            tool,
            occurrence_index,
            line_number,
            env_completed orelse timestamp,
            if (use_err) "/error" else "/content",
            part_text,
        );
    }

    fn appendOutputPart(
        self: *Queue,
        tool: *core.ToolLifecycleRecord,
        occurrence_index: ?usize,
        line_number: usize,
        timestamp: ?[]const u8,
        payload_pointer: []const u8,
        text: []const u8,
    ) !void {
        const source_event_id = if (occurrence_index) |occ_idx|
            self.trace.occurrences.items[occ_idx].sourceEventId()
        else
            null;
        const part_json = try std.json.Stringify.valueAlloc(self.allocator, .{
            .source_event_id = source_event_id,
            .line_number = line_number,
            .timestamp = timestamp,
            .payload_pointer = payload_pointer,
            .text = text,
            .process_results = no_process_results,
        }, .{});
        errdefer self.allocator.free(part_json);
        try tool.output_parts.append(self.allocator, part_json);
    }
};

test "Antigravity file tools retain operations without arguments" {
    const body = "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"write_to_file\"}," ++
        "{\"name\":\"view_file\",\"args\":null},{\"name\":\"edit_file\"}]}";
    const allocator = std.testing.allocator;
    const parse = core.parseSessionTraceBytes;
    var trace = try parse(std.testing.io, allocator, "ide.jsonl", body, 0, .{});
    defer trace.deinit(allocator);
    const ops = [_]core.FileOp{ .write, .read, .edit };
    try std.testing.expectEqual(ops.len, trace.tools.items.len);
    for (ops, trace.tools.items) |op, tool| {
        try std.testing.expectEqual(op, tool.file_op.?);
        try std.testing.expectEqual(0, tool.touched_paths.items.len);
    }
}

test "IDE file tools retain their operations and target paths" {
    const body =
        \\{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"view_file","args":{"AbsolutePath":"/a"}},{"name":"write_to_file","args":{"TargetFile":"/b"}},{"name":"replace_file_content","args":{"TargetFile":"/c"}},{"name":"multi_replace_file_content","args":{"TargetFile":"/d"}}]}
    ;
    const allocator = std.testing.allocator;
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "ide.jsonl",
        body,
        0,
        .{},
    );
    defer trace.deinit(allocator);
    const ops = [_]core.FileOp{ .read, .write, .edit, .edit };
    const paths = [_][]const u8{ "/a", "/b", "/c", "/d" };
    try std.testing.expectEqual(ops.len, trace.tools.items.len);
    for (ops, paths, trace.tools.items) |op, path, tool| {
        try std.testing.expectEqual(op, tool.file_op.?);
        try std.testing.expectEqualStrings(path, tool.touched_paths.items[0]);
        if (op != .read) try std.testing.expectEqual(core.ToolKind.patch_apply, tool.kind);
    }
}

test "antigravity tool envelope and command output unwrappers extract timing and stdout" {
    const raw = "Created At: 2026-12-07T10:00:01Z\nCompleted At: 2026-12-07T10:00:03.500Z\n" ++
        "Command exited with code 2.\n\nCommand output:\n{\"ok\":false}\n";
    const env = parseGenericEnvelope(raw);
    try std.testing.expectEqualStrings("2026-12-07T10:00:01Z", env.created_at.?);
    try std.testing.expectEqualStrings("2026-12-07T10:00:03.500Z", env.completed_at.?);
    const cmd = unwrapCommandOutput(env.body);
    try std.testing.expectEqual(@as(?i64, 2), cmd.exit_code);
    try std.testing.expectEqualStrings("{\"ok\":false}\n", cmd.output_text);

    const spawn_body = "Created the following subagent:\n" ++
        "{\"conversationId\":\"734a9bd3-53a6-4b28-ac72-cb61d8dda8e7\"," ++
        "\"workspaceUris\":[\"file:///Users/tk/workspace/repo\"]}\n" ++
        "The subagent will send you a message when it has completed its task.";
    var spawn = (try parseSpawnOutputAlloc(std.testing.allocator, spawn_body)).?;
    defer spawn.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "734a9bd3-53a6-4b28-ac72-cb61d8dda8e7",
        spawn.conversation_id,
    );
    try std.testing.expectEqualStrings("file:///Users/tk/workspace/repo", spawn.workspace_uri.?);
}

test "unwrapCommandOutput handles truncation banner and preserves literal stdout markers" {
    const truncated = "The tool's output was truncated. Full output saved to /tmp/out.txt.\n" ++
        "Here is the beginning, truncated:\n" ++
        "Command exited with code 7.\n\nCommand output:\nreal stdout\n";
    const parsed = unwrapCommandOutput(truncated);
    try std.testing.expectEqual(@as(?i64, 7), parsed.exit_code);
    try std.testing.expectEqualStrings("real stdout\n", parsed.output_text);

    const literal = "some log\n\nCommand output:\nkept body\n";
    const kept = unwrapCommandOutput(literal);
    try std.testing.expect(kept.exit_code == null);
    try std.testing.expectEqualStrings(literal, kept.output_text);
}

test "tool output_parts uses /error pointer when ERROR or CANCELED supplies error text" {
    const allocator = std.testing.allocator;
    const body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"read_file\"," ++
        "\"args\":{\"Path\":\"/a\"}},{\"name\":\"read_file\",\"args\":{\"Path\":\"/b\"}}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
        "\"status\":\"ERROR\",\"error\":\"permission denied\"}\n" ++
        "{\"step_index\":3,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
        "\"status\":\"CANCELED\",\"content\":\"canceled in content\"}\n";
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "output-parts-err.jsonl",
        body,
        0,
        .{ .include_tool_output_parts = true },
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), trace.tools.items.len);

    var p0 = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trace.tools.items[0].output_parts_json.?,
        .{},
    );
    defer p0.deinit();
    const o0 = p0.value.array.items[0].object;
    try std.testing.expectEqualStrings("/error", o0.get("payload_pointer").?.string);
    try std.testing.expectEqualStrings("permission denied", o0.get("text").?.string);

    var p1 = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trace.tools.items[1].output_parts_json.?,
        .{},
    );
    defer p1.deinit();
    const o1 = p1.value.array.items[0].object;
    try std.testing.expectEqualStrings("/content", o1.get("payload_pointer").?.string);
    try std.testing.expectEqualStrings("canceled in content", o1.get("text").?.string);
}

test "tool output_parts omits absent content/error while preserving explicit empty content" {
    const allocator = std.testing.allocator;
    const body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"go\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[" ++
        "{\"name\":\"read_file\",\"args\":{\"Path\":\"/a\"}}," ++
        "{\"name\":\"read_file\",\"args\":{\"Path\":\"/b\"}}," ++
        "{\"name\":\"read_file\",\"args\":{\"Path\":\"/c\"}}," ++
        "{\"name\":\"read_file\",\"args\":{\"Path\":\"/d\"}}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"RUNNING\"}\n" ++
        "{\"step_index\":3,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"}\n" ++
        "{\"step_index\":4,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"ERROR\"}\n" ++
        "{\"step_index\":5,\"source\":\"SYSTEM\",\"type\":\"GENERIC\"," ++
        "\"status\":\"DONE\",\"content\":\"\"}\n";
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "output-parts-absent.jsonl",
        body,
        0,
        .{ .include_tool_output_parts = true },
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), trace.tools.items.len);
    for (trace.tools.items[0..3]) |tool| {
        try std.testing.expect(tool.output_text == null);
        try std.testing.expect(tool.output_parts_json == null);
    }
    try std.testing.expectEqualStrings("", trace.tools.items[3].output_text.?);
    var p3 = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        trace.tools.items[3].output_parts_json.?,
        .{},
    );
    defer p3.deinit();
    const o3 = p3.value.array.items[0].object;
    try std.testing.expectEqualStrings("/content", o3.get("payload_pointer").?.string);
    try std.testing.expectEqualStrings("", o3.get("text").?.string);
}

test "only a spawn result can supply a worker id" {
    const worker = "{\"conversationId\":\"734a9bd3-53a6-4b28-ac72-cb61d8dda8e7\"}";
    const header = "Created the following subagent:";
    const inputs = [_]struct { []const u8, bool }{
        .{ worker, true },
        .{ "  " ++ worker ++ "\n", true },
        .{ header ++ "\r\n" ++ worker ++ "\r\nConfirmation", true },
        .{ header ++ "\n\n" ++ worker, true },
        .{ "Rejected request: " ++ worker, false },
        .{ "Rejected request:\n" ++ header ++ "\n" ++ worker, false },
        .{ header ++ "\nRejected request: " ++ worker, false },
        .{ "[" ++ worker ++ "]", false },
        .{ worker ++ " refused", false },
        .{ worker ++ worker, false },
        .{ header ++ "\n" ++ worker ++ worker, false },
    };
    for (inputs) |input| {
        const text, const valid = input;
        var result = try parseSpawnOutputAlloc(std.testing.allocator, text);
        defer if (result) |*spawn| spawn.deinit(std.testing.allocator);
        try std.testing.expectEqual(valid, result != null);
    }
}

test "run_command non-zero exit code marks completed tool failed" {
    const allocator = std.testing.allocator;
    const body =
        "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\"," ++
        "\"status\":\"DONE\",\"content\":\"run\"}\n" ++
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"," ++
        "\"status\":\"DONE\",\"tool_calls\":[" ++
        "{\"name\":\"run_command\",\"args\":{\"CommandLine\":\"false\"}}," ++
        "{\"name\":\"run_command\",\"args\":{\"CommandLine\":\"true\"}}]}\n" ++
        "{\"step_index\":2,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"," ++
        "\"content\":\"Command exited with code 2.\\n\\nCommand output:\\nfail\"}\n" ++
        "{\"step_index\":3,\"source\":\"SYSTEM\",\"type\":\"GENERIC\",\"status\":\"DONE\"," ++
        "\"content\":\"Command exited with code 0.\\n\\nCommand output:\\nok\"}\n";
    var trace = try core.parseSessionTraceBytes(
        std.testing.io,
        allocator,
        "cmd-exit-status.jsonl",
        body,
        0,
        .{},
    );
    defer trace.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), trace.tools.items.len);
    try std.testing.expectEqual(@as(?i64, 2), trace.tools.items[0].exit_code);
    try std.testing.expectEqual(
        core.ToolLifecycleStatus.failed,
        trace.tools.items[0].lifecycle_status,
    );
    try std.testing.expectEqual(@as(?i64, 0), trace.tools.items[1].exit_code);
    try std.testing.expectEqual(
        core.ToolLifecycleStatus.completed,
        trace.tools.items[1].lifecycle_status,
    );
}
