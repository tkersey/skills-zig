const std = @import("std");
const claude_parser = @import("claude_parser.zig");
const core = @import("root.zig");
const iso_time = @import("iso_time.zig");
const usage = @import("antigravity_usage.zig");

const dupOpt = claude_parser.dupOpt;
const freeOpt = claude_parser.freeOpt;
const replaceOpt = claude_parser.replaceOpt;
const replaceNullable = claude_parser.replaceNullable;

pub const State = enum {
    idle,
    awaiting_model,
    awaiting_tools,
    errored,
    completed,
};

const WrapperTag = struct {
    open: []const u8,
    close: []const u8,
};

const sibling_wrapper_tags = [_]WrapperTag{
    .{ .open = "<SKILL>", .close = "</SKILL>" },
    .{ .open = "<ADDITIONAL_METADATA>", .close = "</ADDITIONAL_METADATA>" },
    .{ .open = "<USER_SETTINGS_CHANGE>", .close = "</USER_SETTINGS_CHANGE>" },
    .{ .open = "<PLAN>", .close = "</PLAN>" },
};

fn trimLeadingWs(text: []const u8) usize {
    var idx: usize = 0;
    while (idx < text.len and std.mem.indexOfScalar(u8, " \t\r\n", text[idx]) != null) {
        idx += 1;
    }
    return idx;
}

fn matchWrapperPrefix(slice: []const u8) ?WrapperTag {
    for (sibling_wrapper_tags) |tag| {
        if (std.mem.startsWith(u8, slice, tag.open)) return tag;
    }
    return null;
}

fn skipBalancedWrapper(content: []const u8, start: usize, tag: WrapperTag) ?usize {
    std.debug.assert(std.mem.startsWith(u8, content[start..], tag.open));
    var scan = start + tag.open.len;
    var depth: usize = 1;
    var next_open = std.mem.indexOfPos(u8, content, scan, tag.open);
    var next_close = std.mem.indexOfPos(u8, content, scan, tag.close) orelse return null;
    while (depth > 0) {
        if (next_open) |open_pos| {
            if (open_pos < next_close) {
                depth += 1;
                scan = open_pos + tag.open.len;
                next_open = std.mem.indexOfPos(u8, content, scan, tag.open);
                if (next_close < scan) {
                    next_close = std.mem.indexOfPos(u8, content, scan, tag.close) orelse
                        return null;
                }
                continue;
            }
        }
        depth -= 1;
        scan = next_close + tag.close.len;
        if (depth == 0) break;
        next_close = std.mem.indexOfPos(u8, content, scan, tag.close) orelse return null;
        if (next_open) |open_pos| {
            if (open_pos < scan) {
                next_open = std.mem.indexOfPos(u8, content, scan, tag.open);
            }
        }
    }
    return scan;
}

const TrailingCheck = union(enum) {
    valid,
    invalid_at: usize,
};

fn validateTrailingEnvelope(content: []const u8, start: usize) TrailingCheck {
    var cursor = start;
    while (cursor < content.len) {
        cursor += trimLeadingWs(content[cursor..]);
        if (cursor >= content.len) return .valid;
        const tag = matchWrapperPrefix(content[cursor..]) orelse {
            return .{ .invalid_at = cursor };
        };
        cursor = skipBalancedWrapper(content, cursor, tag) orelse return .valid;
    }
    return .valid;
}

fn findOpeningUserRequest(content: []const u8) ?usize {
    const open_tag = "<USER_REQUEST>";
    var cursor: usize = 0;
    while (cursor < content.len) {
        cursor += trimLeadingWs(content[cursor..]);
        if (cursor >= content.len) return null;
        if (std.mem.startsWith(u8, content[cursor..], open_tag)) {
            return cursor + open_tag.len;
        }
        const tag = matchWrapperPrefix(content[cursor..]) orelse return null;
        cursor = skipBalancedWrapper(content, cursor, tag) orelse return null;
    }
    return null;
}

fn findClosingUserRequest(content: []const u8, after_open: usize) ?usize {
    const close_tag = "</USER_REQUEST>";
    var scan = after_open;
    while (std.mem.indexOfPos(u8, content, scan, close_tag)) |close_idx| {
        switch (validateTrailingEnvelope(content, close_idx + close_tag.len)) {
            .valid => return close_idx,
            .invalid_at => |fail_pos| {
                std.debug.assert(fail_pos >= close_idx + close_tag.len);
                scan = fail_pos;
            },
        }
    }
    return null;
}

pub fn extractUserRequest(content: []const u8) []const u8 {
    if (findOpeningUserRequest(content)) |after_open| {
        if (findClosingUserRequest(content, after_open)) |close_idx| {
            return std.mem.trim(u8, content[after_open..close_idx], " \t\r\n");
        }
    }
    return std.mem.trim(u8, content, " \t\r\n");
}

const SystemMessage = struct {
    sender: ?[]const u8 = null,
    body: []const u8,

    fn parse(content: []const u8) SystemMessage {
        const space = " \t\r\n";
        const text = std.mem.trim(u8, content, space);
        const open = "<SYSTEM_MESSAGE>";
        const close = "</SYSTEM_MESSAGE>";
        const wrapped = std.mem.startsWith(u8, text, open);
        const frame = if (wrapped) text[open.len..] else text;
        const header = frame[0 .. std.mem.indexOfScalar(u8, frame, '<') orelse frame.len];
        var fields = std.mem.tokenizeAny(u8, header, space);
        var result = SystemMessage{ .body = text };
        const marker = "content=";
        const first = fields.next() orelse return result;
        if (!std.mem.eql(u8, first, "[Message]")) {
            if (!wrapped or !std.mem.startsWith(u8, first, marker)) return result;
            fields.reset();
        }
        var saw_sender = false;
        const key = "sender=";
        while (fields.next()) |field| {
            if (std.mem.startsWith(u8, field, marker)) {
                const offset = fields.index - field.len + marker.len;
                const body = frame[offset..];
                const end = if (wrapped)
                    std.mem.lastIndexOf(u8, body, close) orelse body.len
                else
                    body.len;
                result.body = std.mem.trim(u8, body[0..end], space);
                break;
            }
            if (std.mem.indexOfScalar(u8, field, '=') == null) break;
            if (saw_sender or !std.mem.startsWith(u8, field, key)) continue;
            saw_sender = true;
            const candidate = field[key.len..];
            if (claude_parser.isUuid(candidate)) result.sender = candidate;
        }
        return result;
    }
};

pub fn extractSystemMessageSender(content: []const u8) ?[]const u8 {
    return SystemMessage.parse(content).sender;
}

pub fn extractSystemMessageBody(content: []const u8) []const u8 {
    return SystemMessage.parse(content).body;
}

pub const TurnUsageTarget = union(enum) {
    none,
    turn: usize,
    pending_opener,
    pending_or_post_error,
    active_or_pending,
};

const PostErrorBuffer = struct {
    has_compaction: bool = false,
    summer: usage.Summer = .{},
    occ_indices: std.ArrayList(usize) = .empty,
    step_indices: std.ArrayList(i64) = .empty,
    deferred_tool_count: i64 = 0,
    deferred_tools: std.ArrayList(core.ToolLifecycleRecord) = .empty,

    fn deinit(self: *PostErrorBuffer, allocator: std.mem.Allocator) void {
        self.occ_indices.deinit(allocator);
        self.step_indices.deinit(allocator);
        for (self.deferred_tools.items) |*tool| tool.deinit(allocator);
        self.deferred_tools.deinit(allocator);
    }

    fn clear(self: *PostErrorBuffer, allocator: std.mem.Allocator) void {
        self.has_compaction = false;
        self.summer = .{};
        self.occ_indices.clearRetainingCapacity();
        self.step_indices.clearRetainingCapacity();
        self.deferred_tool_count = 0;
        for (self.deferred_tools.items) |*tool| tool.deinit(allocator);
        self.deferred_tools.clearRetainingCapacity();
    }
};

const PendingOpener = struct {
    step_index: i64,
    timestamp: ?[]u8 = null,
    origin: []const u8,
    body: []u8,
    occ_idx: ?usize = null,
    invalid_usage: bool = false,

    fn deinit(self: *PendingOpener, allocator: std.mem.Allocator) void {
        freeOpt(allocator, self.timestamp);
        allocator.free(self.body);
        self.* = undefined;
    }
};

pub const Machine = struct {
    allocator: std.mem.Allocator,
    trace: *core.CanonicalSessionTrace,
    options: core.TraceParseOptions,
    summary: bool,
    state: State = .idle,
    pending_tools: usize = 0,
    in_flight_tool: bool = false,
    current_turn: ?usize = null,
    summary_turn_count: i64 = 0,
    summary_status_reason: ?[]const u8 = null,
    pending_opener: ?PendingOpener = null,
    post_error: PostErrorBuffer = .{},
    turn_summers: std.ArrayList(usage.Summer) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        trace: *core.CanonicalSessionTrace,
        options: core.TraceParseOptions,
        summary: bool,
    ) Machine {
        return .{
            .allocator = allocator,
            .trace = trace,
            .options = options,
            .summary = summary,
        };
    }

    pub fn deinit(self: *Machine) void {
        if (self.pending_opener) |*opener| opener.deinit(self.allocator);
        self.post_error.deinit(self.allocator);
        self.turn_summers.deinit(self.allocator);
    }

    pub fn inPostErrorGap(self: *const Machine) bool {
        return self.state == .errored and self.pending_opener == null and self.current_turn != null;
    }

    pub fn recordPostError(self: *Machine, step_index: i64, occ_idx: ?usize) !void {
        if (self.summary or !self.inPostErrorGap()) return;
        try self.post_error.step_indices.append(self.allocator, step_index);
        if (occ_idx) |idx| try self.post_error.occ_indices.append(self.allocator, idx);
    }

    pub fn bufferPostErrorTool(self: *Machine, tool_in: core.ToolLifecycleRecord) !void {
        var tool = tool_in;
        var owned = true;
        errdefer if (owned) tool.deinit(self.allocator);
        if (self.summary or !self.inPostErrorGap()) {
            tool.deinit(self.allocator);
            return;
        }
        self.post_error.deferred_tool_count += 1;
        if (self.options.max_tools) |limit| {
            if (self.post_error.deferred_tools.items.len >= limit) {
                if (tool.call_id) |call_id| {
                    if (!self.trace.omitted_tool_call_ids.contains(call_id)) {
                        const copy = try self.allocator.dupe(u8, call_id);
                        errdefer self.allocator.free(copy);
                        try self.trace.omitted_tool_call_ids.put(self.allocator, copy, {});
                    }
                }
                tool.deinit(self.allocator);
                return;
            }
        }
        try self.post_error.deferred_tools.append(self.allocator, tool);
        owned = false;
    }

    pub fn hasPostErrorStep(self: *const Machine, step_index: i64) bool {
        if (!self.inPostErrorGap()) return false;
        return std.mem.indexOfScalar(i64, self.post_error.step_indices.items, step_index) != null;
    }

    pub fn consumePostErrorSteps(
        self: *Machine,
        seen_steps: *std.AutoHashMapUnmanaged(i64, ?usize),
        turn_pos: usize,
    ) void {
        for (self.post_error.step_indices.items) |step| {
            if (seen_steps.getPtr(step)) |entry| entry.* = turn_pos;
        }
        self.post_error.step_indices.clearRetainingCapacity();
    }

    pub fn awaitingResponse(self: *const Machine) bool {
        return self.state == .awaiting_model or self.state == .awaiting_tools;
    }

    pub fn openTurnPos(self: *const Machine) ?usize {
        if (self.pending_opener != null) return null;
        if (self.state == .idle or self.state == .completed) return null;
        return self.current_turn;
    }

    pub fn setPendingOpenerOccurrence(self: *Machine, occ_idx: ?usize) void {
        if (self.pending_opener) |*opener| opener.occ_idx = occ_idx;
    }

    pub fn pendingOpenerStep(self: *const Machine) ?i64 {
        return if (self.pending_opener) |opener| opener.step_index else null;
    }

    pub fn invalidateTurnUsage(self: *Machine, target: TurnUsageTarget) void {
        if (self.summary) return;
        switch (target) {
            .none => {},
            .turn => |pos| {
                if (pos < self.turn_summers.items.len) {
                    self.turn_summers.items[pos].invalid = true;
                }
            },
            .pending_opener => {
                if (self.pending_opener) |*opener| opener.invalid_usage = true;
            },
            .pending_or_post_error => {
                if (self.pending_opener) |*opener| {
                    opener.invalid_usage = true;
                } else if (self.inPostErrorGap()) {
                    self.post_error.summer.invalid = true;
                }
            },
            .active_or_pending => {
                if (self.pending_opener) |*opener| {
                    opener.invalid_usage = true;
                    return;
                }
                const pos = self.openTurnPos() orelse return;
                if (pos < self.turn_summers.items.len) {
                    self.turn_summers.items[pos].invalid = true;
                }
            },
        }
    }

    pub fn onUserInput(
        self: *Machine,
        step_index: i64,
        timestamp: ?[]const u8,
        content: ?[]const u8,
    ) !?usize {
        try self.closeOpenAsSuperseded();
        self.clearPendingOpener();
        try self.flushDeferredTools(null);
        self.post_error.clear(self.allocator);
        const prompt = if (content) |raw| extractUserRequest(raw) else null;
        const turn_pos = try self.openTurn(step_index, timestamp, "user", prompt);
        self.state = .awaiting_model;
        self.pending_tools = 0;
        self.in_flight_tool = false;
        return turn_pos;
    }

    pub fn onSystemMessage(
        self: *Machine,
        step_index: i64,
        timestamp: ?[]const u8,
        content: ?[]const u8,
    ) !?usize {
        if (self.awaitingResponse()) return self.current_turn;
        const text = content orelse return null;
        self.clearPendingOpener();
        try self.flushDeferredTools(null);
        self.post_error.clear(self.allocator);
        const message = SystemMessage.parse(text);
        const origin: []const u8 = if (message.sender != null) "peer" else "system";
        const body = try self.allocator.dupe(u8, message.body);
        errdefer self.allocator.free(body);
        const ts = try dupOpt(self.allocator, timestamp);
        self.pending_opener = .{
            .step_index = step_index,
            .timestamp = ts,
            .origin = origin,
            .body = body,
        };
        return null;
    }

    pub fn onCheckpoint(self: *Machine, quantity: usage.Quantity) ?usize {
        if (self.pending_opener != null) return null;
        if (self.inPostErrorGap()) {
            if (!self.summary) {
                self.post_error.has_compaction = true;
                self.post_error.summer.add(quantity);
            }
            return null;
        }
        if (!self.awaitingResponse()) return null;
        const pos = self.current_turn orelse return null;
        if (!self.summary) {
            self.trace.turns.items[pos].has_compaction = true;
            self.turn_summers.items[pos].add(quantity);
        }
        return pos;
    }

    pub fn onPlannerResponse(
        self: *Machine,
        step_index: i64,
        line_number: usize,
        timestamp: ?[]const u8,
        status: []const u8,
        model: ?[]const u8,
        content: ?[]const u8,
        err_text: ?[]const u8,
        tool_call_count: usize,
        quantity: usage.Quantity,
    ) !usize {
        const pos = try self.ensureOpenTurn(step_index, timestamp);
        if (!self.summary) {
            self.turn_summers.items[pos].add(quantity);
            if (model) |m| try replaceOpt(self.allocator, &self.trace.turns.items[pos].model, m);
        }
        if (std.mem.eql(u8, status, "CANCELED")) {
            try self.completeAborted(
                pos,
                timestamp,
                "antigravity_canceled",
                err_text orelse "canceled",
            );
            return pos;
        }
        if (std.mem.eql(u8, status, "ERROR")) {
            try self.completeError(pos, timestamp, err_text);
            return pos;
        }
        if (tool_call_count > 0) {
            try self.markAwaitingTools(pos, tool_call_count, content);
            return pos;
        }
        if (std.mem.eql(u8, status, "DONE")) {
            try self.completeDone(pos, line_number, timestamp, content);
            return pos;
        }
        try self.markAwaitingModel(pos, content);
        return pos;
    }

    pub fn expirePendingTools(self: *Machine) void {
        self.pending_tools = 0;
        if (self.state == .awaiting_tools) self.state = .awaiting_model;
    }

    pub fn onGeneric(self: *Machine, status: []const u8) ?usize {
        if (!self.awaitingResponse()) return null;
        if (std.mem.eql(u8, status, "RUNNING")) self.in_flight_tool = true;
        if (self.pending_tools > 0) {
            self.pending_tools -= 1;
            if (self.pending_tools == 0 and self.state == .awaiting_tools) {
                self.state = .awaiting_model;
            }
        }
        return self.current_turn;
    }

    pub fn onErrorMessage(
        self: *Machine,
        step_index: i64,
        timestamp: ?[]const u8,
        err_text: ?[]const u8,
    ) !usize {
        const pos = try self.ensureOpenTurn(step_index, timestamp);
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            self.resetTransientCompletion(turn);
            turn.status = .@"error";
            try replaceOpt(self.allocator, &turn.status_reason, "antigravity_error");
            try replaceNullable(self.allocator, &turn.@"error", err_text);
            try self.setCompletedTime(turn, timestamp);
        }
        self.summary_status_reason = "antigravity_error";
        self.state = .errored;
        self.pending_tools = 0;
        self.in_flight_tool = false;
        return pos;
    }

    pub fn finish(self: *Machine, io: std.Io, source_mtime_ns: i128) !void {
        try self.flushDeferredTools(null);
        self.post_error.clear(self.allocator);
        const count: i64 = if (self.summary)
            self.summary_turn_count
        else
            @intCast(self.trace.turns.items.len);
        self.trace.session.turn_count = count;
        if (!self.summary) {
            for (self.trace.turns.items, self.turn_summers.items) |*turn, summer| {
                summer.applyTurn(turn);
            }
        }
        const open_at_eof = self.state == .awaiting_model or
            self.state == .awaiting_tools or self.in_flight_tool;
        if (open_at_eof and self.current_turn != null) {
            const as_of_ns = self.options.as_of_ns orelse std.Io.Clock.real.now(io).nanoseconds;
            const age_secs = @divTrunc(as_of_ns - source_mtime_ns, std.time.ns_per_s);
            const fresh = age_secs <= self.options.ongoing_threshold_secs;
            const reason = if (fresh) "fresh_ongoing_turn" else "stale_ongoing_file";
            self.trace.session.is_ongoing = fresh;
            try replaceOpt(self.allocator, &self.trace.session.status_reason, reason);
            if (!self.summary) {
                const turn = &self.trace.turns.items[self.current_turn.?];
                turn.status = if (fresh) .ongoing else .aborted;
                try replaceOpt(self.allocator, &turn.status_reason, reason);
            }
            return;
        }
        self.trace.session.is_ongoing = false;
        const final_reason = if (!self.summary and self.current_turn != null)
            self.trace.turns.items[self.current_turn.?].status_reason
        else
            self.summary_status_reason;
        const reason: ?[]const u8 = final_reason orelse if (count == 0) "no_turns" else null;
        if (reason) |text| {
            try replaceOpt(self.allocator, &self.trace.session.status_reason, text);
        }
    }

    fn flushDeferredTools(self: *Machine, turn_pos: ?usize) !void {
        if (self.summary or self.post_error.deferred_tools.items.len == 0) return;
        var moved: usize = 0;
        defer {
            for (self.post_error.deferred_tools.items[moved..]) |*t| t.deinit(self.allocator);
            self.post_error.deferred_tools.clearRetainingCapacity();
        }
        for (self.post_error.deferred_tools.items) |*item| {
            var tool = item.*;
            moved += 1;
            var owned = true;
            errdefer if (owned) tool.deinit(self.allocator);
            if (turn_pos) |pos| {
                const owner = self.trace.turns.items[pos];
                try replaceOpt(self.allocator, &tool.turn_id, owner.turn_id);
                tool.turn_index = owner.turn_index;
            }
            try self.trace.tools.append(self.allocator, tool);
            owned = false;
            try core.retainNewestTools(self.allocator, self.trace, self.options.max_tools);
        }
    }

    fn foldPostError(self: *Machine, pos: usize) !void {
        const owner = self.trace.turns.items[pos];
        try self.flushDeferredTools(pos);
        self.trace.turns.items[pos].tool_count += self.post_error.deferred_tool_count;
        self.post_error.deferred_tool_count = 0;
        if (self.post_error.has_compaction) {
            self.trace.turns.items[pos].has_compaction = true;
        }
        self.turn_summers.items[pos].merge(self.post_error.summer);
        for (self.post_error.occ_indices.items) |idx| {
            if (idx < self.trace.occurrences.items.len) {
                self.trace.occurrences.items[idx].turn_index = owner.turn_index;
            }
        }
        self.post_error.has_compaction = false;
        self.post_error.summer = .{};
        self.post_error.occ_indices.clearRetainingCapacity();
    }

    fn ensureOpenTurn(self: *Machine, step_index: i64, timestamp: ?[]const u8) !usize {
        if (self.pending_opener == null) {
            if (self.current_turn) |pos| {
                if (self.state != .completed) {
                    if (!self.summary) try self.foldPostError(pos);
                    return pos;
                }
            }
        }
        if (self.pending_opener) |*opener| {
            const opener_occ = opener.occ_idx;
            const opener_invalid_usage = opener.invalid_usage;
            defer self.clearPendingOpener();
            const pos = try self.openTurn(
                opener.step_index,
                opener.timestamp orelse timestamp,
                opener.origin,
                opener.body,
            );
            if (!self.summary) {
                if (opener_invalid_usage and pos < self.turn_summers.items.len) {
                    self.turn_summers.items[pos].invalid = true;
                }
                if (opener_occ) |idx| {
                    if (idx < self.trace.occurrences.items.len) {
                        self.trace.occurrences.items[idx].turn_index = @intCast(pos + 1);
                    }
                }
            }
            self.state = .awaiting_model;
            self.pending_tools = 0;
            self.in_flight_tool = false;
            return pos;
        }
        const pos = try self.openTurn(step_index, timestamp, "system", null);
        self.state = .awaiting_model;
        self.pending_tools = 0;
        self.in_flight_tool = false;
        return pos;
    }

    fn openTurn(
        self: *Machine,
        step_index: i64,
        timestamp: ?[]const u8,
        origin: []const u8,
        prompt: ?[]const u8,
    ) !usize {
        try self.flushDeferredTools(null);
        self.post_error.clear(self.allocator);
        if (self.summary) {
            const idx: usize = @intCast(self.summary_turn_count);
            self.summary_turn_count += 1;
            self.current_turn = idx;
            self.summary_status_reason = null;
            return idx;
        }
        const pos = self.trace.turns.items.len;
        const turn_id = try std.fmt.allocPrint(self.allocator, "step-{d}", .{step_index});
        const path = self.allocator.dupe(u8, self.trace.session.path) catch |err| {
            self.allocator.free(turn_id);
            return err;
        };
        var turn = core.TurnRecord{
            .path = path,
            .turn_id = turn_id,
            .turn_index = @intCast(pos + 1),
            .status = .ongoing,
        };
        errdefer turn.deinit(self.allocator);
        turn.session_id = try dupOpt(self.allocator, self.trace.session.session_id);
        turn.started_at = try dupOpt(self.allocator, timestamp);
        turn.origin = try self.allocator.dupe(u8, origin);
        if (prompt) |text| {
            if (text.len > 0) {
                if (self.options.include_message_bodies) {
                    turn.user_message = try self.allocator.dupe(u8, text);
                }
                turn.user_preview = try core.previewAlloc(self.allocator, text);
            }
        }
        try self.turn_summers.append(self.allocator, .{});
        errdefer _ = self.turn_summers.pop();
        try self.trace.turns.append(self.allocator, turn);
        self.current_turn = pos;
        return pos;
    }

    fn closeOpenAsSuperseded(self: *Machine) !void {
        if (self.state != .awaiting_model and self.state != .awaiting_tools) return;
        const pos = self.current_turn orelse return;
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .aborted;
            try replaceOpt(self.allocator, &turn.status_reason, "antigravity_superseded");
        }
        self.summary_status_reason = "antigravity_superseded";
        self.state = .completed;
        self.pending_tools = 0;
        self.in_flight_tool = false;
    }

    fn completeAborted(
        self: *Machine,
        pos: usize,
        timestamp: ?[]const u8,
        reason: []const u8,
        aborted_reason: []const u8,
    ) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            self.resetTransientCompletion(turn);
            turn.status = .aborted;
            try replaceOpt(self.allocator, &turn.status_reason, reason);
            try replaceOpt(self.allocator, &turn.aborted_reason, aborted_reason);
            try self.setCompletedTime(turn, timestamp);
        }
        self.summary_status_reason = reason;
        self.state = .completed;
        self.pending_tools = 0;
        self.in_flight_tool = false;
    }

    fn completeError(
        self: *Machine,
        pos: usize,
        timestamp: ?[]const u8,
        err_text: ?[]const u8,
    ) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            self.resetTransientCompletion(turn);
            turn.status = .@"error";
            try replaceOpt(self.allocator, &turn.status_reason, "antigravity_error");
            try replaceNullable(self.allocator, &turn.@"error", err_text);
            try self.setCompletedTime(turn, timestamp);
        }
        self.summary_status_reason = "antigravity_error";
        self.state = .errored;
        self.pending_tools = 0;
        self.in_flight_tool = false;
    }

    fn resetTransientCompletion(self: *Machine, turn: *core.TurnRecord) void {
        freeOpt(self.allocator, turn.@"error");
        turn.@"error" = null;
        freeOpt(self.allocator, turn.aborted_reason);
        turn.aborted_reason = null;
        freeOpt(self.allocator, turn.status_reason);
        turn.status_reason = null;
        freeOpt(self.allocator, turn.completed_at);
        turn.completed_at = null;
        turn.duration_ms = null;
    }

    fn markAwaitingTools(self: *Machine, pos: usize, count: usize, content: ?[]const u8) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .ongoing;
            self.resetTransientCompletion(turn);
            try self.updateInterimPreview(turn, content);
        }
        self.summary_status_reason = null;
        self.pending_tools = count;
        self.state = .awaiting_tools;
    }

    fn markAwaitingModel(self: *Machine, pos: usize, content: ?[]const u8) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            turn.status = .ongoing;
            self.resetTransientCompletion(turn);
            try self.updateInterimPreview(turn, content);
        }
        self.summary_status_reason = null;
        self.pending_tools = 0;
        self.state = .awaiting_model;
    }

    fn updateInterimPreview(
        self: *Machine,
        turn: *core.TurnRecord,
        content: ?[]const u8,
    ) !void {
        if (content) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) {
                const preview = try core.previewAlloc(self.allocator, trimmed);
                freeOpt(self.allocator, turn.assistant_preview);
                turn.assistant_preview = preview;
            }
        }
    }

    fn completeDone(
        self: *Machine,
        pos: usize,
        line_number: usize,
        timestamp: ?[]const u8,
        content: ?[]const u8,
    ) !void {
        if (!self.summary) {
            const turn = &self.trace.turns.items[pos];
            self.resetTransientCompletion(turn);
            turn.status = .complete;
            try replaceOpt(self.allocator, &turn.status_reason, "antigravity_done");
            if (content) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (trimmed.len > 0) {
                    if (self.options.include_message_bodies) {
                        try replaceOpt(self.allocator, &turn.final_answer, trimmed);
                    }
                    const preview = try core.previewAlloc(self.allocator, trimmed);
                    freeOpt(self.allocator, turn.assistant_preview);
                    turn.assistant_preview = preview;
                    turn.final_answer_line = line_number;
                }
            }
            try self.setCompletedTime(turn, timestamp);
        }
        self.summary_status_reason = "antigravity_done";
        self.state = .completed;
        self.pending_tools = 0;
        self.in_flight_tool = false;
    }

    fn setCompletedTime(self: *Machine, turn: *core.TurnRecord, timestamp: ?[]const u8) !void {
        const ts = timestamp orelse return;
        try replaceOpt(self.allocator, &turn.completed_at, ts);
        const start = turn.started_at orelse return;
        const start_ms = iso_time.parseIsoTimestampMillis(start) orelse return;
        const end_ms = iso_time.parseIsoTimestampMillis(ts) orelse return;
        turn.duration_ms = @max(@as(i64, 0), end_ms - start_ms);
    }

    fn clearPendingOpener(self: *Machine) void {
        if (self.pending_opener) |*opener| {
            opener.deinit(self.allocator);
            self.pending_opener = null;
        }
    }
};

test "antigravity prompt extractors unwrap user request and system message envelopes" {
    const wrapped = "<USER_REQUEST>\n  build seq  \n</USER_REQUEST>\n<SKILL>extra</SKILL>";
    try std.testing.expectEqualStrings("build seq", extractUserRequest(wrapped));
    try std.testing.expectEqualStrings("plain", extractUserRequest("  plain \n"));

    const sys = "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-07T00:00:00Z " ++
        "sender=0a8b36b3-5fd2-47c6-98e4-908d21452104 priority=HIGH content=Audit trace_core\n" ++
        "</SYSTEM_MESSAGE>";
    try std.testing.expectEqualStrings(
        "0a8b36b3-5fd2-47c6-98e4-908d21452104",
        extractSystemMessageSender(sys).?,
    );
    try std.testing.expectEqualStrings("Audit trace_core", extractSystemMessageBody(sys));
    try std.testing.expect(extractSystemMessageSender("sender=not-a-uuid") == null);
}

test "antigravity turn machine handles tool loops, mid-turn system messages, and liveness" {
    const allocator = std.testing.allocator;
    var trace = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "t.jsonl"),
    };
    defer trace.deinit(allocator);
    var machine = Machine.init(allocator, &trace, .{ .as_of_ns = 100 * std.time.ns_per_s }, false);
    defer machine.deinit();

    const t0 = (try machine.onUserInput(
        0,
        "2026-12-07T10:00:00Z",
        "<USER_REQUEST>hi</USER_REQUEST>",
    )).?;
    try std.testing.expectEqual(@as(usize, 0), t0);
    _ = try machine.onPlannerResponse(
        1,
        2,
        "2026-12-07T10:00:01Z",
        "DONE",
        "gemini",
        "",
        null,
        2,
        .{},
    );
    try std.testing.expectEqual(State.awaiting_tools, machine.state);
    const mid = try machine.onSystemMessage(2, "2026-12-07T10:00:02Z", "interleaved");
    try std.testing.expectEqual(@as(?usize, 0), mid);
    _ = machine.onGeneric("DONE");
    try std.testing.expectEqual(State.awaiting_tools, machine.state);
    _ = machine.onGeneric("DONE");
    try std.testing.expectEqual(State.awaiting_model, machine.state);
    _ = try machine.onPlannerResponse(
        5,
        6,
        "2026-12-07T10:00:05Z",
        "DONE",
        "gemini",
        "done",
        null,
        0,
        .{},
    );
    try std.testing.expectEqual(State.completed, machine.state);
    try machine.finish(std.testing.io, 90 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
    try std.testing.expectEqual(core.TurnStatus.complete, trace.turns.items[0].status);
    try std.testing.expectEqual(@as(?i64, 5000), trace.turns.items[0].duration_ms);
    try std.testing.expect(!trace.session.is_ongoing);
}

test "antigravity turn machine preserves ERROR_MESSAGE at EOF, across turns, and allows retry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var err_eof = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "err.jsonl"),
    };
    defer err_eof.deinit(allocator);
    var m1 = Machine.init(allocator, &err_eof, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m1.deinit();
    _ = try m1.onUserInput(0, "2026-12-07T10:00:00Z", "hi");
    _ = try m1.onErrorMessage(1, "2026-12-07T10:00:01Z", "upstream failure");
    try m1.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(core.TurnStatus.@"error", err_eof.turns.items[0].status);
    try std.testing.expectEqualStrings("antigravity_error", err_eof.turns.items[0].status_reason.?);
    try std.testing.expectEqualStrings("antigravity_error", err_eof.session.status_reason.?);
    try std.testing.expect(!err_eof.session.is_ongoing);

    var err_next = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "err2.jsonl"),
    };
    defer err_next.deinit(allocator);
    var m2 = Machine.init(allocator, &err_next, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m2.deinit();
    _ = try m2.onUserInput(0, "2026-12-07T10:00:00Z", "first");
    _ = try m2.onErrorMessage(1, "2026-12-07T10:00:01Z", "boom");
    _ = try m2.onUserInput(2, "2026-12-07T10:00:02Z", "second");
    _ = try m2.onErrorMessage(3, "2026-12-07T10:00:03Z", "transient");
    _ = try m2.onPlannerResponse(
        4,
        5,
        "2026-12-07T10:00:04Z",
        "DONE",
        "gemini",
        "recovered",
        null,
        0,
        .{},
    );
    try m2.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(core.TurnStatus.@"error", err_next.turns.items[0].status);
    try std.testing.expectEqualStrings(
        "antigravity_error",
        err_next.turns.items[0].status_reason.?,
    );
    try std.testing.expectEqual(core.TurnStatus.complete, err_next.turns.items[1].status);
    try std.testing.expect(err_next.turns.items[1].@"error" == null);
}

test "antigravity turn machine treats RUNNING planner response without tool calls as ongoing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var running = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "run.jsonl"),
    };
    defer running.deinit(allocator);
    var m = Machine.init(allocator, &running, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m.deinit();
    _ = try m.onUserInput(0, "2026-12-07T10:00:00Z", "stream");
    _ = try m.onPlannerResponse(
        1,
        2,
        "2026-12-07T10:00:01Z",
        "RUNNING",
        "gemini",
        "thinking...",
        null,
        0,
        .{},
    );
    try m.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(core.TurnStatus.ongoing, running.turns.items[0].status);
    try std.testing.expectEqualStrings(
        "fresh_ongoing_turn",
        running.turns.items[0].status_reason.?,
    );
    try std.testing.expect(running.session.is_ongoing);
}

const GeneratedStepOutcome = struct {
    last_was_error: bool,
    last_was_running: bool,
};

fn stepGeneratedTurn(
    m: *Machine,
    random: std.Random,
    s: usize,
    prev: GeneratedStepOutcome,
) !GeneratedStepOutcome {
    const step: i64 = @intCast(s);
    switch (random.uintLessThan(u8, 6)) {
        0 => {
            _ = try m.onUserInput(step, "2026-12-07T10:00:00Z", "u");
            return .{ .last_was_error = false, .last_was_running = false };
        },
        1 => {
            _ = try m.onErrorMessage(step, "2026-12-07T10:00:01Z", "err");
            return .{ .last_was_error = true, .last_was_running = false };
        },
        2 => {
            _ = try m.onPlannerResponse(
                step,
                s + 1,
                "2026-12-07T10:00:02Z",
                "RUNNING",
                "g",
                "...",
                null,
                0,
                .{},
            );
            return .{ .last_was_error = false, .last_was_running = true };
        },
        3 => {
            _ = try m.onPlannerResponse(
                step,
                s + 1,
                "2026-12-07T10:00:02Z",
                "DONE",
                "g",
                "ok",
                null,
                0,
                .{},
            );
            return .{ .last_was_error = false, .last_was_running = false };
        },
        4 => {
            _ = try m.onPlannerResponse(
                step,
                s + 1,
                "2026-12-07T10:00:02Z",
                "DONE",
                "g",
                "",
                null,
                1,
                .{},
            );
            return .{ .last_was_error = false, .last_was_running = false };
        },
        else => {
            _ = m.onGeneric("DONE");
            return prev;
        },
    }
}

test "antigravity turn machine satisfies error and running laws across generated sequences" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var prng = std.Random.DefaultPrng.init(0x7051_a911);
    const random = prng.random();
    for (0..64) |_| {
        var trace = core.CanonicalSessionTrace{
            .session = try core.SessionRecord.init(allocator, "gen.jsonl"),
        };
        defer trace.deinit(allocator);
        var m = Machine.init(allocator, &trace, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
        defer m.deinit();
        var outcome = GeneratedStepOutcome{ .last_was_error = false, .last_was_running = false };
        const steps = 1 + random.uintLessThan(usize, 14);
        for (0..steps) |s| outcome = try stepGeneratedTurn(&m, random, s, outcome);
        try m.finish(io, 10 * std.time.ns_per_s);
        if (outcome.last_was_error) {
            const last_turn = trace.turns.items[trace.turns.items.len - 1];
            try std.testing.expectEqual(core.TurnStatus.@"error", last_turn.status);
            try std.testing.expectEqualStrings("antigravity_error", trace.session.status_reason.?);
            try std.testing.expect(!trace.session.is_ongoing);
        }
        if (outcome.last_was_running) {
            try std.testing.expect(trace.session.is_ongoing);
            try std.testing.expectEqualStrings("fresh_ongoing_turn", trace.session.status_reason.?);
        }
    }
}

test "extractSystemMessageSender ignores sender=<uuid> inside content payload" {
    const body =
        "<SYSTEM_MESSAGE>[Message] sender=scheduler content=Quoted " ++
        "sender=10000000-0000-4000-8000-000000000001</SYSTEM_MESSAGE>";
    try std.testing.expect(extractSystemMessageSender(body) == null);
    const valid =
        "<SYSTEM_MESSAGE>[Message] timestamp=2026-12-07T00:00:00Z " ++
        "sender=10000000-0000-4000-8000-000000000001 content=hi</SYSTEM_MESSAGE>";
    try std.testing.expectEqualStrings(
        "10000000-0000-4000-8000-000000000001",
        extractSystemMessageSender(valid).?,
    );
}

test "planner ERROR stays recoverable in same turn and retry clears stale completed_at" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var trace = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "retry.jsonl"),
    };
    defer trace.deinit(allocator);
    var m = Machine.init(allocator, &trace, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m.deinit();
    _ = try m.onUserInput(0, "2026-12-07T10:00:00Z", "go");
    _ = try m.onPlannerResponse(
        1,
        2,
        "2026-12-07T10:00:01Z",
        "ERROR",
        "gemini-3",
        null,
        "429",
        0,
        .{},
    );
    _ = try m.onPlannerResponse(
        2,
        3,
        "2026-12-07T10:00:02Z",
        "RUNNING",
        "gemini-3",
        "retrying",
        null,
        0,
        .{},
    );
    try m.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
    try std.testing.expect(trace.turns.items[0].completed_at == null);
    try std.testing.expect(trace.turns.items[0].duration_ms == null);
}

test "extractUserRequest skips USER_REQUEST inside SKILL block and onGeneric keeps errored turn" {
    const wrapped = "<SKILL>Mention <USER_REQUEST>doc</USER_REQUEST></SKILL>\n" ++
        "<USER_REQUEST>real prompt</USER_REQUEST>";
    try std.testing.expectEqualStrings("real prompt", extractUserRequest(wrapped));

    const trailing_skill = "<USER_REQUEST>\n  build seq  \n</USER_REQUEST>\n" ++
        "<SKILL>Strip <USER_REQUEST> and </USER_REQUEST> tags</SKILL>";
    try std.testing.expectEqualStrings("build seq", extractUserRequest(trailing_skill));

    const embedded_skill = "<USER_REQUEST>Handle <SKILL>foo</SKILL> safely</USER_REQUEST>";
    try std.testing.expectEqualStrings(
        "Handle <SKILL>foo</SKILL> safely",
        extractUserRequest(embedded_skill),
    );

    const quoted_close = "<USER_REQUEST>fix </USER_REQUEST> tag</USER_REQUEST>";
    try std.testing.expectEqualStrings("fix </USER_REQUEST> tag", extractUserRequest(quoted_close));

    const unclosed_trailing = "<USER_REQUEST>hi</USER_REQUEST>\n<SKILL>cut </USER_REQUEST>";
    try std.testing.expectEqualStrings("hi", extractUserRequest(unclosed_trailing));

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var trace = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "err-generic.jsonl"),
    };
    defer trace.deinit(allocator);
    var m = Machine.init(allocator, &trace, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m.deinit();
    _ = try m.onUserInput(0, "2026-12-07T10:00:00Z", "go");
    _ = try m.onErrorMessage(1, "2026-12-07T10:00:01Z", "boom");
    try std.testing.expect(m.onGeneric("RUNNING") == null);
    try m.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqual(core.TurnStatus.@"error", trace.turns.items[0].status);
}

test "extractUserRequest handles unclosed prompt SKILL, nested SKILL, and trailing metadata" {
    const unclosed_in_prompt =
        "<USER_REQUEST>How does <SKILL> work?</USER_REQUEST>\n<SKILL>docs</SKILL>";
    try std.testing.expectEqualStrings(
        "How does <SKILL> work?",
        extractUserRequest(unclosed_in_prompt),
    );

    const nested_skill = "<USER_REQUEST>audit</USER_REQUEST>\n" ++
        "<SKILL>See <SKILL>...</SKILL> and </USER_REQUEST></SKILL>";
    try std.testing.expectEqualStrings("audit", extractUserRequest(nested_skill));

    const trailing_meta = "<USER_REQUEST>fix</USER_REQUEST>\n" ++
        "<ADDITIONAL_METADATA>tag=</USER_REQUEST></ADDITIONAL_METADATA>";
    try std.testing.expectEqualStrings("fix", extractUserRequest(trailing_meta));

    const trailing_settings = "<USER_REQUEST>prefs</USER_REQUEST>\n" ++
        "<USER_SETTINGS_CHANGE>tag=</USER_REQUEST></USER_SETTINGS_CHANGE>";
    try std.testing.expectEqualStrings("prefs", extractUserRequest(trailing_settings));

    const quoted_plus_meta = "<USER_REQUEST>fix </USER_REQUEST> tag</USER_REQUEST>\n" ++
        "<ADDITIONAL_METADATA>x=</USER_REQUEST></ADDITIONAL_METADATA>\n" ++
        "<SKILL>See <SKILL>inner</SKILL> and </USER_REQUEST></SKILL>";
    try std.testing.expectEqualStrings(
        "fix </USER_REQUEST> tag",
        extractUserRequest(quoted_plus_meta),
    );

    const leading_nested =
        "<SKILL>See <SKILL>inner</SKILL> <USER_REQUEST>fake</USER_REQUEST></SKILL>\n" ++
        "<ADDITIONAL_METADATA><USER_REQUEST>meta</USER_REQUEST></ADDITIONAL_METADATA>\n" ++
        "<USER_REQUEST>real</USER_REQUEST>";
    try std.testing.expectEqualStrings("real", extractUserRequest(leading_nested));

    const unwrapped_quote = "Please explain <USER_REQUEST>foo</USER_REQUEST> tags";
    try std.testing.expectEqualStrings(unwrapped_quote, extractUserRequest(unwrapped_quote));
}

test "skipBalancedWrapper handles deeply nested sibling wrappers in linear time" {
    const allocator = std.testing.allocator;
    const depth: usize = 4096;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    for (0..depth) |_| try buf.appendSlice(allocator, "<SKILL>");
    try buf.appendSlice(allocator, "<USER_REQUEST>ignored</USER_REQUEST>");
    for (0..depth) |_| try buf.appendSlice(allocator, "</SKILL>");
    try buf.appendSlice(allocator, "\n<USER_REQUEST>real body</USER_REQUEST>");
    try std.testing.expectEqualStrings("real body", extractUserRequest(buf.items));

    var unclosed: std.ArrayList(u8) = .empty;
    defer unclosed.deinit(allocator);
    for (0..depth) |_| try unclosed.appendSlice(allocator, "<SKILL>");
    try unclosed.appendSlice(allocator, "<USER_REQUEST>still unclosed</USER_REQUEST>");
    for (0..depth - 1) |_| try unclosed.appendSlice(allocator, "</SKILL>");
    try std.testing.expectEqualStrings(unclosed.items, extractUserRequest(unclosed.items));
}

test "errored turn transitions clear stale error, completed_at, and duration_ms" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var trace = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "err-transitions.jsonl"),
    };
    defer trace.deinit(allocator);
    var m = Machine.init(allocator, &trace, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m.deinit();

    _ = try m.onUserInput(0, "2026-12-07T10:00:00Z", "t1");
    _ = try m.onErrorMessage(1, "2026-12-07T10:00:05Z", "boom1");
    _ = try m.onPlannerResponse(2, 3, null, "CANCELED", "gemini-3", null, null, 0, .{});
    const t1 = trace.turns.items[0];
    try std.testing.expectEqual(core.TurnStatus.aborted, t1.status);
    try std.testing.expect(t1.@"error" == null);
    try std.testing.expect(t1.completed_at == null);
    try std.testing.expect(t1.duration_ms == null);

    _ = try m.onUserInput(3, "2026-12-07T10:01:00Z", "t2");
    _ = try m.onErrorMessage(4, "2026-12-07T10:01:05Z", "boom2");
    _ = try m.onPlannerResponse(5, 6, "not-a-time", "DONE", "gemini-3", "ok", null, 0, .{});
    const t2 = trace.turns.items[1];
    try std.testing.expectEqual(core.TurnStatus.complete, t2.status);
    try std.testing.expect(t2.@"error" == null);
    try std.testing.expectEqualStrings("not-a-time", t2.completed_at.?);
    try std.testing.expect(t2.duration_ms == null);

    _ = try m.onUserInput(6, "2026-12-07T10:02:00Z", "t3");
    _ = try m.onErrorMessage(7, "2026-12-07T10:02:05Z", "first");
    _ = try m.onErrorMessage(8, null, null);
    try m.finish(io, 10 * std.time.ns_per_s);
    const t3 = trace.turns.items[2];
    try std.testing.expectEqual(core.TurnStatus.@"error", t3.status);
    try std.testing.expect(t3.@"error" == null);
    try std.testing.expect(t3.completed_at == null);
    try std.testing.expect(t3.duration_ms == null);
}

test "inter-turn and post-turn checkpoints do not fabricate open turns or consume opener" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var trace = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "checkpoint-turns.jsonl"),
    };
    defer trace.deinit(allocator);
    var m = Machine.init(allocator, &trace, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m.deinit();

    try std.testing.expect(m.onCheckpoint(.{}) == null);
    try std.testing.expectEqual(@as(usize, 0), trace.turns.items.len);

    _ = try m.onSystemMessage(
        0,
        "2026-12-07T10:00:00Z",
        "[Message] sender=0a8b36b3-5fd2-47c6-98e4-908d21452104 content=peer task",
    );
    try std.testing.expect(m.onCheckpoint(.{}) == null);
    try std.testing.expectEqual(@as(usize, 0), trace.turns.items.len);
    try std.testing.expect(m.pending_opener != null);

    _ = try m.onPlannerResponse(1, 2, "2026-12-07T10:00:01Z", "DONE", "g", "done", null, 0, .{});
    try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
    try std.testing.expectEqualStrings("peer", trace.turns.items[0].origin.?);

    try std.testing.expect(m.onCheckpoint(.{}) == null);
    try std.testing.expectEqual(@as(usize, 1), trace.turns.items.len);
    try m.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expect(!trace.session.is_ongoing);
    try std.testing.expectEqual(core.TurnStatus.complete, trace.turns.items[0].status);
}

test "content-less SYSTEM_MESSAGE preserves queued pending_opener and its taint" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var trace = core.CanonicalSessionTrace{
        .session = try core.SessionRecord.init(allocator, "contentless-sys.jsonl"),
    };
    defer trace.deinit(allocator);
    var m = Machine.init(allocator, &trace, .{ .as_of_ns = 10 * std.time.ns_per_s }, false);
    defer m.deinit();

    _ = try m.onSystemMessage(
        0,
        "2026-12-07T10:00:00Z",
        "[Message] sender=0a8b36b3-5fd2-47c6-98e4-908d21452104 content=peer hello",
    );
    m.invalidateTurnUsage(.pending_opener);
    try std.testing.expect(try m.onSystemMessage(1, "2026-12-07T10:00:01Z", null) == null);
    try std.testing.expect(m.pending_opener != null);
    _ = try m.onPlannerResponse(2, 3, "2026-12-07T10:00:02Z", "DONE", "g", "ok", null, 0, .{
        .present = true,
        .state = .usable,
        .input = 10,
        .output = 5,
        .total = 15,
    });
    try m.finish(io, 10 * std.time.ns_per_s);
    try std.testing.expectEqualStrings("peer", trace.turns.items[0].origin.?);
    try std.testing.expectEqualStrings("peer hello", trace.turns.items[0].user_message.?);
    try std.testing.expect(trace.turns.items[0].total_tokens == null);
}

test "a sender is a header field and never a quoted message or a key suffix" {
    const id = "10000000-0000-4000-8000-000000000001";
    const msg = "[Message] sender=" ++ id ++ " content=quoted";
    for ([_][]const u8{
        "<SYSTEM_MESSAGE>content=quote " ++ msg ++ "</SYSTEM_MESSAGE>",
        "<SYSTEM_MESSAGE></SYSTEM_MESSAGE>" ++ msg,
        "<SYSTEM_MESSAGE>quoted " ++ msg ++ "</SYSTEM_MESSAGE>",
        "quoted\n" ++ msg,
        "quoted <SYSTEM_MESSAGE>" ++ msg,
        "prefix" ++ msg,
        "[Message]sender=" ++ id,
        "[Message] not_sender=" ++ id,
        "[Message] sender=scheduler sender=" ++ id,
    }) |text| try std.testing.expect(extractSystemMessageSender(text) == null);
    for ([_][]const u8{
        msg,
        " \r\n" ++ msg,
        " \t<SYSTEM_MESSAGE>\n" ++ msg ++ "</SYSTEM_MESSAGE>",
    }) |text| try std.testing.expectEqualStrings(id, extractSystemMessageSender(text).?);
}

test "system messages unwrap only the content field of a leading header" {
    const id = "10000000-0000-4000-8000-000000000001";
    const header = "[Message] sender=" ++ id ++ " content=";
    const quote = "<SYSTEM_MESSAGE>" ++ header ++ "quoted</SYSTEM_MESSAGE>";
    for ([_][]const u8{
        "Do not set content=debug",
        "Quoted " ++ quote ++ " is literal",
        "Quoted " ++ quote,
        "content=debug",
        "Before </SYSTEM_MESSAGE> after",
        "[Message] not_content=keep",
        "[Message] please keep content=literal",
    }) |text| {
        try std.testing.expectEqualStrings(text, extractSystemMessageBody(text));
        try std.testing.expect(extractSystemMessageSender(text) == null);
    }
    const prompt = "Read " ++ quote ++ " content=verbatim";
    try std.testing.expectEqualStrings(
        prompt,
        extractSystemMessageBody("<SYSTEM_MESSAGE>content=" ++ prompt ++ "</SYSTEM_MESSAGE>"),
    );
    for ([_][]const u8{
        header ++ prompt,
        "<SYSTEM_MESSAGE>\n" ++ header ++ prompt ++ "\n</SYSTEM_MESSAGE>",
        "[Message] sender=" ++ id ++ " not_content=skip content=" ++ prompt,
    }) |text| {
        try std.testing.expectEqualStrings(id, extractSystemMessageSender(text).?);
        try std.testing.expectEqualStrings(prompt, extractSystemMessageBody(text));
    }
    try std.testing.expectEqualStrings(
        "Do not set content=debug",
        extractSystemMessageBody("[Message] sender=scheduler content=Do not set content=debug"),
    );
}

test "zero-turn sessions record no_turns status_reason in full and summary modes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |summary| {
        var trace = core.CanonicalSessionTrace{
            .session = .{ .path = try allocator.dupe(u8, "empty.jsonl") },
        };
        defer trace.deinit(allocator);
        var machine = Machine.init(allocator, &trace, .{}, summary);
        defer machine.deinit();
        try machine.finish(io, 10 * std.time.ns_per_s);
        try std.testing.expectEqual(@as(i64, 0), trace.session.turn_count);
        try std.testing.expect(!trace.session.is_ongoing);
        try std.testing.expectEqualStrings("no_turns", trace.session.status_reason.?);
    }
}
